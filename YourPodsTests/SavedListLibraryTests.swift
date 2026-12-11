import os
import XCTest
@testable import YourPods

/// The on-device saved-list library and its file store: the listener's edits, the caps,
/// the tombstone rule, the sync-facing methods, and the one-file-per-list persistence. Every test works in its
/// own temp directory and never sleeps: `flushPendingWrites()` is how a test knows a write landed.
@MainActor
final class SavedListLibraryTests: XCTestCase {

    private var directory: URL!
    private var libraries: [SavedListLibrary] = []
    private var tick = 0

    override func setUp() async throws {
        try await super.setUp()
        directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("saved-lists-\(UUID().uuidString)", isDirectory: true)
        libraries = []
        tick = 0
    }

    override func tearDown() async throws {
        for library in libraries { await library.flushPendingWrites() }
        try? FileManager.default.removeItem(at: directory)
        directory = nil
        libraries = []
        try await super.tearDown()
    }

    // MARK: - Helpers

    /// A clock that moves one second on every read, so no two lists share a `createdAt`.
    private func nextDate() -> Date {
        tick += 1
        return Date(timeIntervalSinceReferenceDate: 800_000_000 + Double(tick))
    }

    private func makeLibrary(now: (() -> Date)? = nil) -> SavedListLibrary {
        let library = SavedListLibrary(store: SavedListFileStore(directory: directory),
                                       now: now ?? { [unowned self] in self.nextDate() })
        libraries.append(library)
        return library
    }

    private func episode(_ n: Int) -> SavedListItemDraft {
        SavedListItemDraft(podcastUrl: "https://feed.example/rss", episodeUrl: "https://cdn.example/ep-\(n).mp3",
                           episodeGuid: "guid-\(n)", title: "Episode \(n)", podcastTitle: "Show",
                           artUrl: "https://cdn.example/art.jpg", clip: nil)
    }

    /// A moment or topic of episode `ep`, with its clip id in lowercase unless `uppercased`.
    private func clip(_ kind: String, _ n: Int, of ep: Int, uppercased: Bool = false) -> SavedListItemDraft {
        var draft = episode(ep)
        let id = "ultra-\(kind):00000000-0000-4000-8000-\(String(format: "%012d", n))"
        draft.clip = SavedListClip(
            id: uppercased ? id.uppercased() : id, title: "A \(kind)", startSec: 10, endSec: 70,
            parts: kind == "topic" ? [QueueClipPart(startSec: 10, endSec: 30), QueueClipPart(startSec: 50, endSec: 70)] : nil)
        return draft
    }

    private func key(_ draft: SavedListItemDraft) -> String {
        SavedListRules.rowKey(episodeUrl: draft.episodeUrl, clipId: draft.clip?.id)
    }

    private func key(_ item: SavedListItem) -> String {
        SavedListRules.rowKey(episodeUrl: item.episodeUrl, clipId: item.clip?.id)
    }

    /// The error a typed-throwing edit raised, or nil when it did not throw.
    private func thrown<T>(_ body: @autoclosure () throws(SavedListError) -> T) -> SavedListError? {
        do throws(SavedListError) {
            _ = try body()
            return nil
        } catch {
            return error
        }
    }

    /// A list the engine has synced with `accounts`: made through the library, then given a base per account
    /// through `apply`, the way a sync pass records it.
    private func makeSynced(_ library: SavedListLibrary, _ name: String, accounts: [String],
                            drafts: [SavedListItemDraft] = []) throws -> SavedList {
        var list = try library.create(name: name, drafts: drafts)
        for account in accounts {
            list.bases[account] = SavedListBase(version: 1, name: list.name, itemIds: list.items.map(\.id),
                                                appliedAt: Date(timeIntervalSinceReferenceDate: 0))
        }
        library.apply(list)
        return list
    }

    private func fileURL(_ id: String) -> URL { directory.appendingPathComponent("\(id).json") }

    /// The list as its file holds it, or nil when there is no file.
    private func onDisk(_ id: String) throws -> SavedList? {
        guard FileManager.default.fileExists(atPath: fileURL(id).path) else { return nil }
        return try JSONDecoder().decode(SavedList.self, from: Data(contentsOf: fileURL(id)))
    }

    // MARK: - create

    func test_create_validatesNameAndCaps_table() throws {
        let library = makeLibrary()
        var calls = 0
        library.onLocalWrite = { calls += 1 }
        let five = (0..<5).map { episode($0) }
        var nul = episode(1)
        nul.title = "a\u{0}b"
        let rows: [(name: String, drafts: [SavedListItemDraft], expected: SavedListError?, why: String)] = [
            ("Road trip", five, nil, "an ordinary list"),
            ("  Padded \n", [], nil, "an empty list is a list, and its name is trimmed"),
            (String(repeating: "a", count: 120), five, nil, "120 code points are kept"),
            ("", five, .invalidName, "an empty name"),
            ("  \n ", five, .invalidName, "a name of only whitespace"),
            (String(repeating: "a", count: 121), five, .invalidName, "121 code points are over the cap"),
            ("a\u{0}b", five, .invalidName, "U+0000 in the name"),
            ("Full", (0..<500).map { episode($0) }, nil, "500 items fit"),
            ("Over", (0..<501).map { episode($0) }, .listFull, "501 items do not"),
            ("Empty URL", [episode(1), episode(2).with(episodeUrl: "")], .unstorableItem, "an item with no episode URL"),
            ("NUL title", [nul], .unstorableItem, "U+0000 in an item"),
        ]
        for row in rows {
            let before = library.lists
            calls = 0
            do throws(SavedListError) {
                let created = try library.create(name: row.name, drafts: row.drafts)
                XCTAssertNil(row.expected, row.why)
                XCTAssertEqual(created.name, row.name.trimmingCharacters(in: .whitespacesAndNewlines), row.why)
                XCTAssertEqual(created.namedAt, created.createdAt, row.why)
                XCTAssertEqual(created.items.count, row.drafts.count, row.why)
                XCTAssertEqual(library.lists.count, before.count + 1, row.why)
                XCTAssertEqual(library.lists.last, created, row.why)
                XCTAssertEqual(calls, 1, row.why)
            } catch {
                XCTAssertEqual(error, row.expected, row.why)
                XCTAssertEqual(library.lists, before, "\(row.why): a refused create changes nothing")
                XCTAssertEqual(calls, 0, "\(row.why): a refused create is not a local write")
            }
        }

        // The list cap counts live lists only, and every listener meets it, Vault included.
        let capped = makeLibrary()
        for n in 0..<(SavedListRules.maxLists - 1) { _ = try capped.create(name: "List \(n)", drafts: []) }
        let synced = try makeSynced(capped, "Synced", accounts: ["acct"])   // the 100th
        XCTAssertEqual(capped.lists.count, 100)
        XCTAssertEqual(thrown(try capped.create(name: "One too many", drafts: [])), .tooManyLists)
        XCTAssertEqual(capped.lists.count, 100, "the refused create made nothing")

        capped.delete(synced.id)   // a synced list leaves a tombstone, which is not a live list
        XCTAssertEqual(capped.lists.count, 99)
        XCTAssertEqual(capped.allRecords().count, 100)
        XCTAssertNil(thrown(try capped.create(name: "Room again", drafts: [])),
                     "a tombstone does not count against the cap")
        XCTAssertEqual(capped.lists.count, 100)
        XCTAssertEqual(capped.allRecords().count, 101)
        XCTAssertEqual(thrown(try capped.create(name: "Full again", drafts: [])), .tooManyLists)
    }

    func test_create_dedupesDraftsByRowKey() throws {
        let library = makeLibrary()
        let laterCopy = episode(1).with(title: "Later copy")
        let topic = clip("topic", 1, of: 1)
        let drafts = [episode(1), episode(2), laterCopy, topic, clip("topic", 1, of: 1, uppercased: true),
                      clip("moment", 1, of: 1), episode(2)]

        let created = try library.create(name: "Dedupe", drafts: drafts)

        XCTAssertEqual(created.items.map(key), [key(episode(1)), key(episode(2)), key(topic), key(clip("moment", 1, of: 1))],
                       "duplicates collapse to the first, in order; a clip is not its episode")
        XCTAssertEqual(created.items.first?.title, "Episode 1", "the first copy wins")
        XCTAssertEqual(Set(created.items.map(\.id)).count, created.items.count, "every item has its own id")
        for item in created.items {
            XCTAssertEqual(item.id, item.id.lowercased())
            XCTAssertNotNil(UUID(uuidString: item.id), "an item id is a UUID")
            XCTAssertFalse(item.locked)
            XCTAssertFalse(item.refused)
        }
        XCTAssertEqual(UUID(uuidString: created.id)?.uuidString.lowercased(), created.id, "a list id is a lowercase UUID")
    }

    func test_itemKind_followsTheClipIdPrefix_thenParts() throws {
        let parts = [QueueClipPart(startSec: 1, endSec: 2)]
        let rows: [(clipId: String?, parts: [QueueClipPart]?, expected: String, why: String)] = [
            (nil, nil, "episode", "no clip is an episode"),
            ("ultra-moment:abc", nil, "moment", "the moment prefix"),
            ("ultra-topic:abc", parts, "topic", "the topic prefix"),
            ("ultra-topic:abc", nil, "topic", "the prefix wins over missing parts"),
            ("ultra-moment:abc", parts, "moment", "the prefix wins over parts"),
            ("ULTRA-TOPIC:ABC", nil, "topic", "the prefix is read in lowercase"),
            ("other:abc", parts, "topic", "no known prefix: parts mean a topic"),
            ("other:abc", nil, "moment", "no known prefix and no parts: a moment"),
        ]
        let library = makeLibrary()
        for row in rows {
            var draft = episode(1)
            if let clipId = row.clipId {
                draft.clip = SavedListClip(id: clipId, title: "c", startSec: 1, endSec: 2, parts: row.parts)
            }
            let created = try library.create(name: "Kinds", drafts: [draft])
            XCTAssertEqual(created.items.first?.kind, row.expected, row.why)
        }
    }

    // MARK: - add

    func test_add_sameEpisodeTwice_isAlreadyThere() throws {
        let library = makeLibrary()
        var calls = 0
        let list = try library.create(name: "Adds", drafts: [])
        library.onLocalWrite = { calls += 1 }

        XCTAssertEqual(try library.add(episode(1), to: list.id), .added)
        XCTAssertEqual(calls, 1)
        XCTAssertEqual(try library.add(episode(1).with(title: "Same row, new title"), to: list.id), .alreadyThere)
        XCTAssertEqual(calls, 1, "a duplicate writes nothing")
        XCTAssertEqual(library.list(list.id)?.items.map(\.title), ["Episode 1"])

        // The URL is compared exactly: another case is another row.
        XCTAssertEqual(try library.add(episode(1).with(episodeUrl: "https://cdn.example/EP-1.mp3"), to: list.id), .added)
        XCTAssertEqual(library.list(list.id)?.items.count, 2)

        XCTAssertEqual(thrown(try library.add(episode(2), to: "no-such-list")), .notFound)
        XCTAssertEqual(thrown(try library.add(episode(2).with(episodeUrl: ""), to: list.id)), .unstorableItem)
        XCTAssertEqual(calls, 2, "a refused add is not a local write")
    }

    func test_add_topicAndItsEpisode_areTwoItems() throws {
        let library = makeLibrary()
        let list = try library.create(name: "Clips", drafts: [])

        XCTAssertEqual(try library.add(episode(1), to: list.id), .added)
        XCTAssertEqual(try library.add(clip("topic", 1, of: 1), to: list.id), .added, "a topic is not its episode")
        XCTAssertEqual(try library.add(clip("moment", 2, of: 1), to: list.id), .added, "nor is a moment")
        XCTAssertEqual(try library.add(clip("topic", 1, of: 1, uppercased: true), to: list.id), .alreadyThere,
                       "the clip id's case is folded")

        let items = try XCTUnwrap(library.list(list.id)).items
        XCTAssertEqual(items.map(\.kind), ["episode", "topic", "moment"])
        XCTAssertEqual(items.map(\.episodeUrl), Array(repeating: episode(1).episodeUrl, count: 3))
        XCTAssertEqual(items.dropFirst().first?.clip?.parts?.count, 2)
        XCTAssertNil(items.last?.clip?.parts)
    }

    func test_add_toFullList_isListFull() throws {
        let library = makeLibrary()
        var calls = 0
        let list = try library.create(name: "Full", drafts: (0..<SavedListRules.maxItems).map { episode($0) })
        library.onLocalWrite = { calls += 1 }

        XCTAssertEqual(thrown(try library.add(episode(500), to: list.id)), .listFull)
        XCTAssertEqual(library.list(list.id)?.items.count, 500)
        XCTAssertEqual(try library.add(episode(0), to: list.id), .alreadyThere,
                       "a row the full list holds is already there, not a refusal")
        XCTAssertEqual(calls, 0)

        // One slot freed: the add lands at the end.
        library.remove(itemId: (try XCTUnwrap(list.items.first)).id, from: list.id)
        XCTAssertEqual(try library.add(episode(500), to: list.id), .added)
        XCTAssertEqual(library.list(list.id)?.items.last?.title, "Episode 500", "an add appends")
        XCTAssertEqual(library.list(list.id)?.items.count, 500)
    }

    // MARK: - rename

    func test_rename_stampsNamedAt() throws {
        var stamp = Date(timeIntervalSinceReferenceDate: 1000)
        let library = makeLibrary(now: { stamp })
        let list = try library.create(name: "Old", drafts: [episode(1)])
        XCTAssertEqual(list.namedAt, stamp)

        stamp = Date(timeIntervalSinceReferenceDate: 2000)
        try library.rename(list.id, to: "  New name \n")
        let renamed = try XCTUnwrap(library.list(list.id))
        XCTAssertEqual(renamed.name, "New name", "the name is trimmed")
        XCTAssertEqual(renamed.namedAt, stamp, "a rename is stamped when the listener named it")
        XCTAssertEqual(renamed.createdAt, list.createdAt, "createdAt never moves")
        XCTAssertEqual(renamed.items, list.items)

        stamp = Date(timeIntervalSinceReferenceDate: 3000)
        var calls = 0
        library.onLocalWrite = { calls += 1 }
        XCTAssertEqual(thrown(try library.rename(list.id, to: "  ")), .invalidName)
        XCTAssertEqual(thrown(try library.rename(list.id, to: String(repeating: "a", count: 121))), .invalidName)
        XCTAssertNil(thrown(try library.rename("no-such-list", to: "Anything")), "an unknown id is a no-op")
        XCTAssertEqual(library.list(list.id), renamed, "a refused or unknown rename changes nothing")
        XCTAssertEqual(calls, 0)
    }

    // MARK: - delete

    func test_delete_syncedWithAnyAccount_leavesHiddenTombstone() async throws {
        let accountSets = [["acct-a"], ["acct-b"], ["acct-a", "acct-b"]]
        for accounts in accountSets {
            let library = makeLibrary()
            let synced = try makeSynced(library, "Synced", accounts: accounts, drafts: [episode(1), episode(2)])
            let other = try library.create(name: "Other", drafts: [])

            library.delete(synced.id)

            XCTAssertEqual(library.lists.map(\.id), [other.id], "\(accounts): the list leaves the screen")
            XCTAssertNil(library.list(synced.id), "\(accounts): list(_:) never answers with a tombstone")
            let record = try XCTUnwrap(library.allRecords().first { $0.id == synced.id }, "\(accounts)")
            XCTAssertTrue(record.deletedLocally, "\(accounts)")
            XCTAssertEqual(record.bases, synced.bases, "\(accounts): the tombstone keeps its bases for the engine")
            XCTAssertEqual(record.items, synced.items)

            await library.flushPendingWrites()
            let file = try XCTUnwrap(onDisk(synced.id), "\(accounts): the file stays")
            XCTAssertTrue(file.deletedLocally)

            let reloaded = makeLibrary()
            await reloaded.load()
            XCTAssertEqual(reloaded.lists.map(\.id), [other.id], "\(accounts): a tombstone stays hidden after a reload")
            XCTAssertEqual(reloaded.allRecords().filter(\.deletedLocally).map(\.id), [synced.id])

            try? FileManager.default.removeItem(at: directory)   // the next row starts from an empty directory
        }
    }

    func test_delete_neverSynced_purges() async throws {
        let library = makeLibrary()
        let list = try library.create(name: "Local only", drafts: [episode(1)])
        let kept = try library.create(name: "Kept", drafts: [])
        await library.flushPendingWrites()
        XCTAssertNotNil(try onDisk(list.id))

        library.delete(list.id)

        XCTAssertEqual(library.lists.map(\.id), [kept.id])
        XCTAssertEqual(library.allRecords().map(\.id), [kept.id], "no tombstone is left")
        await library.flushPendingWrites()
        XCTAssertNil(try onDisk(list.id), "the file is gone")
        XCTAssertNotNil(try onDisk(kept.id))

        library.delete(list.id)   // already gone: a no-op
        library.delete("no-such-list")
        XCTAssertEqual(library.lists.map(\.id), [kept.id])
    }

    // MARK: - dropBase / forgetAccount

    func test_dropBase_lastBaseOfATombstone_purges() async throws {
        let library = makeLibrary()
        let list = try makeSynced(library, "Two accounts", accounts: ["a", "b"])
        library.delete(list.id)

        library.dropBase(for: "a", of: list.id)
        XCTAssertEqual(library.allRecords().first?.bases.keys.sorted(), ["b"], "the tombstone waits for b's DELETE")
        XCTAssertEqual(library.allRecords().first?.deletedLocally, true)

        library.dropBase(for: "b", of: list.id)
        XCTAssertTrue(library.allRecords().isEmpty, "no base left: the tombstone is purged")
        await library.flushPendingWrites()
        XCTAssertNil(try onDisk(list.id), "and so is its file")

        // A live list only loses the base.
        let live = try makeSynced(library, "Live", accounts: ["a"])
        library.dropBase(for: "a", of: live.id)
        XCTAssertEqual(library.list(live.id)?.bases.isEmpty, true)
        XCTAssertNotNil(library.list(live.id), "a live list stays")
        library.dropBase(for: "a", of: "no-such-list")   // no crash, no effect
        XCTAssertEqual(library.allRecords().map(\.id), [live.id])
    }

    func test_forgetAccount_dropsThatAccountsBasesOnly() async throws {
        let library = makeLibrary()
        let both = try makeSynced(library, "Both", accounts: ["a", "b"], drafts: [episode(1)])
        let onlyA = try makeSynced(library, "Only a", accounts: ["a"])
        let onlyB = try makeSynced(library, "Only b", accounts: ["b"])
        let local = try library.create(name: "Never synced", drafts: [])
        let tombstoneOnlyA = try makeSynced(library, "Tombstone a", accounts: ["a"])
        let tombstoneBoth = try makeSynced(library, "Tombstone a+b", accounts: ["a", "b"])
        library.delete(tombstoneOnlyA.id)
        library.delete(tombstoneBoth.id)

        library.forgetAccount("a")

        func bases(_ id: String) -> [String]? {
            library.allRecords().first { $0.id == id }?.bases.keys.sorted()
        }
        XCTAssertEqual(bases(both.id), ["b"])
        XCTAssertEqual(bases(onlyA.id), [], "a live list stays, with no base for a")
        XCTAssertNotNil(library.list(onlyA.id))
        XCTAssertEqual(bases(onlyB.id), ["b"], "another account's base is untouched")
        XCTAssertEqual(bases(local.id), [])
        XCTAssertNil(bases(tombstoneOnlyA.id), "a tombstone left with no base is purged")
        XCTAssertEqual(bases(tombstoneBoth.id), ["b"], "a tombstone that still has b's base stays")
        XCTAssertEqual(library.allRecords().first { $0.id == tombstoneBoth.id }?.deletedLocally, true)
        XCTAssertEqual(library.list(both.id)?.items, both.items, "the items are untouched")

        await library.flushPendingWrites()
        XCTAssertNil(try onDisk(tombstoneOnlyA.id), "the purged tombstone's file is gone")
        let reloaded = makeLibrary()
        await reloaded.load()
        XCTAssertEqual(reloaded.allRecords(), library.allRecords(), "the dropped bases were written")
    }

    // MARK: - The create marker

    func test_delete_withOnlyACreateMarker_leavesATombstone() async throws {
        let library = makeLibrary()
        var list = try library.create(name: "Sent", drafts: [episode(1)])
        list.createSentTo = ["acct"]   // a create went out whose answer was never applied
        library.apply(list)

        library.delete(list.id)

        XCTAssertTrue(library.lists.isEmpty, "the list leaves the screen")
        let record = try XCTUnwrap(library.allRecords().first { $0.id == list.id }, "the server may hold it")
        XCTAssertTrue(record.deletedLocally)
        XCTAssertEqual(record.createSentTo, ["acct"])
        await library.flushPendingWrites()
        XCTAssertEqual(try onDisk(list.id)?.deletedLocally, true, "the tombstone's file stays")
    }

    func test_dropBaseAndForgetAccount_clearTheCreateMarker_andPurgeWhenNothingIsLeft() async throws {
        let drops: [(name: String, drop: @MainActor (SavedListLibrary, String, String) -> Void)] = [
            ("dropBase", { library, account, id in library.dropBase(for: account, of: id) }),
            ("forgetAccount", { library, account, _ in library.forgetAccount(account) }),
        ]
        for row in drops {
            let library = makeLibrary()
            var onlyMarker = try library.create(name: "Marker only", drafts: [])
            onlyMarker.createSentTo = ["a"]
            library.apply(onlyMarker)
            var markerAndBase = try makeSynced(library, "Marker and b's base", accounts: ["b"])
            markerAndBase.createSentTo = ["a"]
            library.apply(markerAndBase)
            var live = try library.create(name: "Live", drafts: [])
            live.createSentTo = ["a", "b"]
            library.apply(live)
            library.delete(onlyMarker.id)
            library.delete(markerAndBase.id)

            for id in [onlyMarker.id, markerAndBase.id, live.id] {
                row.drop(library, "a", id)
            }

            func record(_ id: String) -> SavedList? { library.allRecords().first { $0.id == id } }
            XCTAssertNil(record(onlyMarker.id), "\(row.name): no base and no marker left: purged")
            XCTAssertEqual(record(markerAndBase.id)?.deletedLocally, true, "\(row.name): b's DELETE is still owed")
            XCTAssertNil(record(markerAndBase.id)?.createSentTo, "\(row.name)")
            XCTAssertEqual(record(markerAndBase.id)?.bases.keys.sorted(), ["b"], "\(row.name)")
            XCTAssertEqual(library.list(live.id)?.createSentTo, ["b"], "\(row.name): a live list only loses a's mark")
            await library.flushPendingWrites()
            XCTAssertNil(try onDisk(onlyMarker.id), "\(row.name): the purged tombstone's file is gone")
            try? FileManager.default.removeItem(at: directory)   // the next row starts from an empty directory
        }
    }

    func test_fileWithoutTheCreateMarker_stillLoads() async throws {
        let library = makeLibrary()
        let list = try makeSynced(library, "Written before R20", accounts: ["a"], drafts: [episode(1)])
        await library.flushPendingWrites()
        var object = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: fileURL(list.id)))
                                       as? [String: Any])
        XCTAssertNil(object["createSentTo"], "a nil marker is not written")
        object["createSentTo"] = nil
        try JSONSerialization.data(withJSONObject: object).write(to: fileURL(list.id))

        let reloaded = makeLibrary()
        await reloaded.load()
        XCTAssertEqual(reloaded.list(list.id), list, "a file with no marker loads as no marker")

        var marked = list
        marked.createSentTo = ["a", "b"]
        library.apply(marked)
        await library.flushPendingWrites()
        let again = makeLibrary()
        await again.load()
        XCTAssertEqual(again.list(list.id)?.createSentTo, ["a", "b"], "and a marker survives a reload")
    }

    // MARK: - move

    func test_move_reordersItems() throws {
        let library = makeLibrary()
        var calls = 0
        library.onLocalWrite = { calls += 1 }
        let rows: [(from: [Int], to: Int, expected: [Int], why: String)] = [
            ([0], 3, [1, 2, 0, 3], "first item to just before the fourth"),
            ([3], 0, [3, 0, 1, 2], "last item to the front"),
            ([2], 4, [0, 1, 3, 2], "to the end"),
            ([0, 1], 4, [2, 3, 0, 1], "two items to the end, keeping their order"),
            ([1, 3], 0, [1, 3, 0, 2], "two items from apart to the front"),
            ([1], 1, [0, 1, 2, 3], "to its own place is no move"),
            ([1], 2, [0, 1, 2, 3], "to just after itself is no move"),
            ([5], 0, [0, 1, 2, 3], "an offset out of range is ignored"),
            ([0], 9, [0, 1, 2, 3], "a destination out of range is ignored"),
        ]
        for row in rows {
            let list = try library.create(name: "Move", drafts: (0..<4).map { episode($0) })
            calls = 0

            library.move(in: list.id, fromOffsets: IndexSet(row.from), toOffset: row.to)

            let titles = library.list(list.id)?.items.map(\.title)
            XCTAssertEqual(titles, row.expected.map { "Episode \($0)" }, row.why)
            XCTAssertEqual(calls, row.expected == [0, 1, 2, 3] ? 0 : 1,
                           "\(row.why): only a move that changes the order is a local write")
            library.delete(list.id)
        }
        library.move(in: "no-such-list", fromOffsets: [0], toOffset: 1)   // an unknown id is a no-op
    }

    // MARK: - persistence

    func test_edits_survive_reload() async throws {
        var stamp = Date(timeIntervalSinceReferenceDate: 3000)
        let first = makeLibrary(now: { stamp })
        let third = try first.create(name: "C", drafts: [episode(1)])          // created at 3000
        stamp = Date(timeIntervalSinceReferenceDate: 1000)
        let firstMade = try first.create(name: "A", drafts: [episode(2), episode(3)])
        stamp = Date(timeIntervalSinceReferenceDate: 2000)
        let second = try first.create(name: "B", drafts: [])
        stamp = Date(timeIntervalSinceReferenceDate: 4000)
        try first.rename(second.id, to: "B renamed")
        _ = try first.add(clip("topic", 1, of: 9), to: firstMade.id)
        first.remove(itemId: (try XCTUnwrap(firstMade.items.first)).id, from: firstMade.id)
        first.move(in: firstMade.id, fromOffsets: [0], toOffset: 2)
        let tombstone = try makeSynced(first, "T", accounts: ["acct"])
        first.delete(tombstone.id)
        let purged = try first.create(name: "Gone", drafts: [])
        first.delete(purged.id)
        await first.flushPendingWrites()

        XCTAssertEqual(first.lists.map(\.name), ["A", "B renamed", "C"], "createdAt order, not creation order")

        let reloaded = makeLibrary()
        XCTAssertFalse(reloaded.isLoaded)
        XCTAssertTrue(reloaded.lists.isEmpty, "nothing shows before load()")
        await reloaded.load()
        XCTAssertTrue(reloaded.isLoaded)
        XCTAssertEqual(reloaded.lists, first.lists)
        XCTAssertEqual(reloaded.lists.map(\.id), [firstMade.id, second.id, third.id])
        XCTAssertEqual(reloaded.allRecords(), first.allRecords(), "tombstones come back too")
        XCTAssertEqual(reloaded.allRecords().filter(\.deletedLocally).map(\.id), [tombstone.id])
        // [Episode 2, Episode 3] + a topic of episode 9, minus the first, then the first moved to the end.
        XCTAssertEqual(reloaded.list(firstMade.id)?.items.map(\.title), ["Episode 9", "Episode 3"],
                       "add, remove and move were all written")
    }

    func test_unreadableFile_isSkippedAndKept() async throws {
        let first = makeLibrary()
        let good = try first.create(name: "Good", drafts: [episode(1)])
        await first.flushPendingWrites()

        let garbage = Data("this is not json".utf8)
        let truncated = try Data(contentsOf: fileURL(good.id)).prefix(20)
        let misnamed = try Data(contentsOf: fileURL(good.id))
        let emptyObject = Data("{}".utf8)
        let files: [(name: String, data: Data)] = [
            ("garbage.json", garbage),
            ("truncated.json", Data(truncated)),
            ("misnamed.json", misnamed),      // a valid list filed under another list's name
            ("empty-object.json", emptyObject),
            ("notes.txt", garbage),
        ]
        for file in files { try file.data.write(to: directory.appendingPathComponent(file.name)) }

        let reloaded = makeLibrary()
        await reloaded.load()

        XCTAssertTrue(reloaded.isLoaded)
        XCTAssertEqual(reloaded.lists.map(\.id), [good.id], "unreadable files are skipped")
        XCTAssertEqual(reloaded.allRecords().map(\.id), [good.id])
        for file in files {
            let kept = try Data(contentsOf: directory.appendingPathComponent(file.name))
            XCTAssertEqual(kept, file.data, "\(file.name) is never deleted or rewritten")
        }

        // The library still works around the bad files.
        let added = try reloaded.create(name: "After", drafts: [])
        await reloaded.flushPendingWrites()
        XCTAssertNotNil(try onDisk(added.id))
        XCTAssertEqual(reloaded.lists.count, 2)
    }

    func test_load_mergesWithEditsMadeBeforeIt() async throws {
        let first = makeLibrary()
        let onDiskAlready = try first.create(name: "A", drafts: [episode(1)])
        await first.flushPendingWrites()

        let second = makeLibrary()
        let early = try second.create(name: "B", drafts: [episode(2)])   // an edit before load() has run
        await second.load()

        XCTAssertEqual(second.lists.map(\.id), [onDiskAlready.id, early.id], "each list once, in createdAt order")
        XCTAssertEqual(second.list(early.id)?.items.count, 1)
        await second.load()   // a second load changes nothing
        XCTAssertEqual(second.lists.count, 2)
    }

    /// Two loads can be out at once: the launch's, the engine's before a pass, a screen's, and the return to
    /// the foreground's. The one that ends second read the disk before the first had ended, so its snapshot can be stale.
    /// Here it still holds a list the library purged in between, and appending it would bring the purged list back. Once a
    /// load has ended, a later one appends nothing.
    func test_aSecondConcurrentLoad_doesNotBringBackAListPurgedAfterTheFirst() async throws {
        let writer = makeLibrary()
        let purged = try writer.create(name: "Purged after the first load", drafts: [episode(1)])
        await writer.flushPendingWrites()

        // The first read of the file goes through. The second reads the bytes too, then parks until the test lets it go.
        let reads = OSAllocatedUnfairLock(initialState: 0)
        let release = DispatchSemaphore(value: 0)
        addTeardownBlock { release.signal() }   // never leave the store parked, even when an assertion fails first
        let parked = expectation(description: "the second load read the file, then parked")
        let store = SavedListFileStore(directory: directory, readFile: { url in
            let data = try Data(contentsOf: url)
            if reads.withLock({ count in count += 1; return count }) == 2 {
                parked.fulfill()
                release.wait()
            }
            return data
        })
        let library = SavedListLibrary(store: store, now: { [unowned self] in self.nextDate() })
        libraries.append(library)

        let loads = [Task { await library.load() }, Task { await library.load() }]
        await fulfillment(of: [parked], timeout: 5)
        let deadline = Date().addingTimeInterval(5)
        while !library.isLoaded && Date() < deadline { await Task.yield() }
        XCTAssertTrue(library.isLoaded, "precondition: the first load ended")
        XCTAssertEqual(library.allRecords().map(\.id), [purged.id], "precondition: it read the list")

        library.purge(purged.id)   // a pass purges it (deleted elsewhere) while the second load is still out
        release.signal()
        for load in loads { await load.value }
        await library.flushPendingWrites()

        XCTAssertEqual(library.allRecords().map(\.id), [], "the second load's stale snapshot did not bring the list back")
        XCTAssertTrue(library.lists.isEmpty)
        XCTAssertNil(try onDisk(purged.id), "and its file is gone")
    }

    func test_unlistableDirectory_leavesIsLoadedFalse() async throws {
        // A directory that does not exist yet is a successful, empty load.
        let fresh = makeLibrary()
        await fresh.load()
        XCTAssertTrue(fresh.isLoaded, "a missing directory is an empty store, not a failure")
        XCTAssertTrue(fresh.lists.isEmpty)

        // A path whose parent is a regular file cannot be listed at all (ENOTDIR).
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let blocker = directory.appendingPathComponent("blocker")
        try Data("not a directory".utf8).write(to: blocker)
        let unlistable = blocker.appendingPathComponent("Lists", isDirectory: true)
        let library = SavedListLibrary(store: SavedListFileStore(directory: unlistable),
                                       now: { [unowned self] in self.nextDate() })
        libraries.append(library)
        let early = try library.create(name: "Early", drafts: [episode(1)])   // its file write fails too

        await library.load()

        XCTAssertFalse(library.isLoaded, "a directory that could not be listed is not a load")
        XCTAssertEqual(library.lists.map(\.id), [early.id], "a failed load changes no records")
        XCTAssertEqual(library.allRecords().map(\.id), [early.id])

        // The path becomes listable (another library writes a list there): a later load() retries and succeeds.
        try FileManager.default.removeItem(at: blocker)
        let writer = SavedListLibrary(store: SavedListFileStore(directory: unlistable),
                                      now: { [unowned self] in self.nextDate() })
        libraries.append(writer)
        let onDisk = try writer.create(name: "On disk", drafts: [])
        await writer.flushPendingWrites()

        await library.load()

        XCTAssertTrue(library.isLoaded, "a later load() retries")
        XCTAssertEqual(Set(library.lists.map(\.id)), [early.id, onDisk.id], "the in-memory list and the disk list")
    }

    func test_sealedFile_leavesIsLoadedFalse_otherReadFailuresAreSkipped() async throws {
        let writer = makeLibrary()
        let kept = try writer.create(name: "Readable", drafts: [episode(1)])
        let target = try writer.create(name: "Target", drafts: [episode(2)])
        await writer.flushPendingWrites()
        let targetName = "\(target.id).json"

        let sealedUnderlying = NSError(domain: NSCocoaErrorDomain, code: CocoaError.fileReadUnknown.rawValue,
                                       userInfo: [NSUnderlyingErrorKey: NSError(domain: NSPOSIXErrorDomain, code: Int(EACCES))])
        // The same rule as TranslationRecordStore: a data-protection error is a failed load, anything else a bad file.
        let rows: [(error: any Error, sealed: Bool, why: String)] = [
            (CocoaError(.fileReadNoPermission), true, "Cocoa fileReadNoPermission"),
            (NSError(domain: NSPOSIXErrorDomain, code: Int(EPERM)), true, "POSIX EPERM"),
            (NSError(domain: NSPOSIXErrorDomain, code: Int(EACCES)), true, "POSIX EACCES"),
            (sealedUnderlying, true, "EACCES as the underlying error"),
            (CocoaError(.fileReadNoSuchFile), false, "a file that vanished between listing and reading"),
            (CocoaError(.fileReadCorruptFile), false, "a corrupt file"),
        ]
        for row in rows {
            let error = row.error
            let sealed = OSAllocatedUnfairLock(initialState: true)
            let store = SavedListFileStore(directory: directory, readFile: { url in
                if url.lastPathComponent == targetName, sealed.withLock({ $0 }) { throw error }
                return try Data(contentsOf: url)
            })
            let library = SavedListLibrary(store: store, now: { [unowned self] in self.nextDate() })
            libraries.append(library)

            await library.load()

            if row.sealed {
                XCTAssertFalse(library.isLoaded, "\(row.why): a sealed file is not an absent list")
                XCTAssertTrue(library.lists.isEmpty, "\(row.why): a failed load changes no records")
                XCTAssertTrue(library.allRecords().isEmpty, row.why)

                sealed.withLock { $0 = false }   // unlocked: a later load() retries
                await library.load()
                XCTAssertTrue(library.isLoaded, "\(row.why): a later load() retries")
                XCTAssertEqual(Set(library.lists.map(\.id)), [kept.id, target.id], row.why)
            } else {
                XCTAssertTrue(library.isLoaded, row.why)
                XCTAssertEqual(library.lists.map(\.id), [kept.id], "\(row.why): that file is skipped, the rest load")
            }
            XCTAssertTrue(FileManager.default.fileExists(atPath: fileURL(target.id).path),
                          "\(row.why): the file is kept either way")
        }
    }

    func test_rapidEdits_landInOrder_andARemoveFollowsItsWrite() async throws {
        let library = makeLibrary()
        let list = try library.create(name: "Rapid", drafts: [])
        for n in 0..<30 { _ = try library.add(episode(n), to: list.id) }
        try library.rename(list.id, to: "Final")
        let gone = try library.create(name: "Gone", drafts: [episode(1)])
        library.delete(gone.id)
        let again = try library.create(name: "Again", drafts: [])
        library.delete(again.id)

        await library.flushPendingWrites()

        XCTAssertEqual(try onDisk(list.id), library.list(list.id), "the last write wins on disk")
        XCTAssertEqual(library.list(list.id)?.items.count, 30)
        XCTAssertNil(try onDisk(gone.id), "a remove lands after the write it follows")
        XCTAssertNil(try onDisk(again.id))
    }

    // MARK: - onLocalWrite

    func test_localEdits_callOnLocalWrite_syncApplyDoesNot() async throws {
        let library = makeLibrary()
        var calls = 0
        library.onLocalWrite = { calls += 1 }
        func expect(_ count: Int, _ why: String, line: UInt = #line) {
            XCTAssertEqual(calls, count, why, line: line)
        }

        // Listener edits: each is one local write.
        let list = try library.create(name: "Edits", drafts: [episode(1), clip("topic", 1, of: 1)])
        expect(1, "create")
        try library.rename(list.id, to: "Renamed")
        expect(2, "rename")
        XCTAssertEqual(try library.add(episode(3), to: list.id), .added)
        expect(3, "add")
        XCTAssertEqual(try library.add(episode(3), to: list.id), .alreadyThere)
        expect(3, "an add that finds the row is not a write")
        library.remove(itemId: (try XCTUnwrap(list.items.first)).id, from: list.id)
        expect(4, "remove")
        library.remove(itemId: "no-such-item", from: list.id)
        library.remove(itemId: (try XCTUnwrap(list.items.last)).id, from: "no-such-list")
        expect(4, "a remove that finds nothing is not a write")
        library.move(in: list.id, fromOffsets: [0], toOffset: 2)
        expect(5, "move")
        library.move(in: list.id, fromOffsets: [0], toOffset: 0)
        expect(5, "a move that changes nothing is not a write")
        XCTAssertNil(thrown(try library.rename("no-such-list", to: "X")))
        XCTAssertEqual(thrown(try library.rename(list.id, to: "")), .invalidName)
        expect(5, "a rename that is a no-op or refused is not a write")
        let doomed = try library.create(name: "Doomed", drafts: [])
        expect(6, "create")
        library.delete(doomed.id)
        expect(7, "delete")
        library.delete(doomed.id)
        expect(7, "deleting what is gone is not a write")

        // Sync-facing methods: the engine's own writes never come back as listener edits.
        var synced = try XCTUnwrap(library.list(list.id))
        let base = SavedListBase(version: 3, name: "Server name", itemIds: synced.items.map(\.id),
                                 appliedAt: Date(timeIntervalSinceReferenceDate: 1))
        synced.bases["acct"] = base
        synced.name = "Server name"
        library.apply(synced)
        XCTAssertEqual(library.list(list.id)?.name, "Server name")
        XCTAssertEqual(library.list(list.id)?.bases["acct"], base)
        library.markClipListsForReread()
        XCTAssertEqual(library.list(list.id)?.needsReread, true)
        library.markListsForReread(holding: [key(episode(3))])
        library.dropBase(for: "acct", of: list.id)
        XCTAssertEqual(library.list(list.id)?.bases.isEmpty, true)
        library.forgetAccount("acct")
        _ = library.allRecords()
        library.purge(list.id)
        XCTAssertTrue(library.allRecords().isEmpty)
        expect(7, "apply, purge, the re-read marks, dropBase and forgetAccount never call onLocalWrite")
    }

    func test_apply_replacesOrInserts_andPurgeForgets() async throws {
        let library = makeLibrary()
        let local = try library.create(name: "Local", drafts: [episode(1)])
        let server = SavedList(id: SavedListRules.newId(), name: "From the server",
                               namedAt: Date(timeIntervalSinceReferenceDate: 10),
                               createdAt: Date(timeIntervalSinceReferenceDate: 5), items: [], bases: [:],
                               deletedLocally: false, needsReread: false, uploadBlocked: false)

        library.apply(server)
        XCTAssertEqual(library.list(server.id), server, "an unknown id is inserted")
        XCTAssertEqual(library.lists.map(\.id), [server.id, local.id], "in createdAt order")

        var changed = server
        changed.name = "Renamed by the server"
        library.apply(changed)
        XCTAssertEqual(library.lists.count, 2, "a known id is replaced, not added")
        XCTAssertEqual(library.list(server.id)?.name, "Renamed by the server")

        await library.flushPendingWrites()
        XCTAssertEqual(try onDisk(server.id), changed, "apply saves")

        library.purge(server.id)
        XCTAssertNil(library.list(server.id))
        XCTAssertEqual(library.allRecords().map(\.id), [local.id])
        await library.flushPendingWrites()
        XCTAssertNil(try onDisk(server.id), "purge removes the file")
        library.purge("no-such-list")   // a no-op
    }

    // MARK: - re-read marks

    func test_markClipListsForReread_marksOnlyListsWithClips() async throws {
        let library = makeLibrary()
        let plain = try library.create(name: "Episodes only", drafts: [episode(1), episode(2)])
        let withMoment = try library.create(name: "Moment", drafts: [episode(1), clip("moment", 1, of: 2)])
        let withTopic = try library.create(name: "Topic", drafts: [clip("topic", 1, of: 3)])
        let empty = try library.create(name: "Empty", drafts: [])
        let tombstone = try makeSynced(library, "Deleted", accounts: ["acct"], drafts: [clip("topic", 2, of: 4)])
        library.delete(tombstone.id)

        library.markClipListsForReread()

        let flags = Dictionary(uniqueKeysWithValues: library.allRecords().map { ($0.id, $0.needsReread) })
        XCTAssertEqual(flags[plain.id], false)
        XCTAssertEqual(flags[withMoment.id], true)
        XCTAssertEqual(flags[withTopic.id], true)
        XCTAssertEqual(flags[empty.id], false)
        XCTAssertEqual(flags[tombstone.id], false, "a list waiting for its DELETE is not read")

        await library.flushPendingWrites()
        XCTAssertEqual(try onDisk(withTopic.id)?.needsReread, true, "the mark is saved")
        XCTAssertEqual(try onDisk(plain.id)?.needsReread, false)
    }

    func test_markListsForReread_holdingRowKeys_marksOnlyThoseLists() throws {
        let library = makeLibrary()
        let one = try library.create(name: "One", drafts: [episode(1), episode(2)])
        let two = try library.create(name: "Two", drafts: [episode(3), clip("topic", 1, of: 3)])
        let three = try library.create(name: "Three", drafts: [episode(4)])
        let rows: [(keys: Set<String>, expected: [String], why: String)] = [
            ([key(episode(2))], [one.id], "an episode row"),
            ([key(clip("topic", 1, of: 3))], [two.id], "a clip row"),
            ([key(episode(2)), key(episode(4))], [one.id, three.id], "two keys reach two lists"),
            ([key(episode(3))], [two.id], "an episode key reaches the list holding the episode row"),
            (["https://cdn.example/EP-1.mp3"], [], "the URL is matched exactly"),
            ([SavedListRules.rowKey(episodeUrl: episode(4).episodeUrl, clipId: "ultra-topic:other")], [],
             "a clip key does not match the episode row"),
            ([], [], "no keys, no marks"),
        ]
        for row in rows {
            for record in library.allRecords() {
                var cleared = record
                cleared.needsReread = false
                library.apply(cleared)
            }

            library.markListsForReread(holding: row.keys)

            let marked = library.allRecords().filter(\.needsReread).map(\.id)
            XCTAssertEqual(Set(marked), Set(row.expected), row.why)
        }
    }
}

// MARK: - Draft tweaks

private extension SavedListItemDraft {
    func with(title: String? = nil, episodeUrl: String? = nil) -> SavedListItemDraft {
        var copy = self
        if let title { copy.title = title }
        if let episodeUrl { copy.episodeUrl = episodeUrl }
        return copy
    }
}
