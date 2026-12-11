import XCTest
@testable import YourPods

/// What the saved-list orchestrator and parity tests share: an engine over a
/// loaded library that holds one list no account has synced, and the names a recording spy files the list routes under.
enum SavedListTestSupport {

    /// Every name `SavedListRecordingSpy` records a list route under.
    static let routeNames: Set<String> = ["fetchLists", "fetchList", "putList", "deleteList", "addListItem",
                                          "removeListItem", "orderList"]

    /// The Firebase UID an engine made here reads as signed in, unless a test passes its own. No test reads the real Firebase
    /// session, which this simulator's app data may hold.
    static let firebaseUID = "firebase-uid-test"

    /// An engine over a library in its own temp directory (removed at teardown), loaded, and holding one list that no
    /// account has synced: a pass for any account uploads it, so a pass that ran leaves a base behind. The engine's account
    /// key is the active profile's server host and `firebaseUID`.
    @MainActor
    static func makeEngine(_ test: XCTestCase, firebaseUID: @escaping @MainActor () -> String? = { SavedListTestSupport.firebaseUID })
        async throws -> (engine: SavedListSyncEngine, list: SavedList) {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("saved-list-support-\(UUID().uuidString)", isDirectory: true)
        let library = SavedListLibrary(store: SavedListFileStore(directory: directory))
        let engine = SavedListSyncEngine(library: library, debounce: .zero, firebaseUID: firebaseUID)
        test.addTeardownBlock { @MainActor in
            await engine.waitUntilIdle()
            await library.flushPendingWrites()
            try? FileManager.default.removeItem(at: directory)
        }
        await library.load()
        XCTAssertTrue(library.isLoaded, "precondition: the library is loaded, or every pass skips")
        let list = try library.create(name: "Road trip", drafts: [
            SavedListItemDraft(podcastUrl: "https://feeds.example.com/show.xml", episodeUrl: "https://cdn.example.com/1.mp3",
                               episodeGuid: "ep-1", title: "Episode 1", podcastTitle: "Show",
                               artUrl: "https://cdn.example.com/art.jpg", clip: nil),
        ])
        XCTAssertTrue(list.bases.isEmpty, "precondition: no account has synced the list")
        return (engine, list)
    }

    /// The list as the library holds it now.
    @MainActor
    static func record(_ id: String, in engine: SavedListSyncEngine) -> SavedList? {
        engine.library.allRecords().first { $0.id == id }
    }
}

/// A spy that also takes the saved-list routes, answering as an account that holds no list: an
/// empty index, a `201` to every create, and `410` to a route that names a list. Each call is filed through
/// `recordListCall` under its name (`SavedListTestSupport.routeNames`), so a test sees whether, and in what order, the
/// lists step reached the client the orchestrator holds.
protocol SavedListRecordingSpy: SavedListSyncCapable {
    func recordListCall(_ name: String) async
}

extension SavedListRecordingSpy {
    func fetchLists() async throws(SavedListWireError) -> ServerListIndex {
        await recordListCall("fetchLists")
        return ServerListIndex(lists: [], deleted: [], timestamp: "2026-11-18T12:00:00Z")
    }

    func fetchList(id: String) async throws(SavedListWireError) -> ServerList {
        await recordListCall("fetchList")
        throw .gone
    }

    func putList(id: String, name: String, clientUpdatedAt: String,
                 items: [ServerListItemInput]?) async throws(SavedListWireError) -> ServerListPutAnswer {
        await recordListCall("putList")
        return ServerListPutAnswer(created: true, version: 1, name: name, itemCount: items?.count ?? 0, refused: [],
                                   merged: [])
    }

    func deleteList(id: String) async throws(SavedListWireError) {
        await recordListCall("deleteList")
    }

    func addListItem(listId: String, item: ServerListItemInput) async throws(SavedListWireError) -> ServerListAddAnswer {
        await recordListCall("addListItem")
        throw .gone
    }

    func removeListItem(listId: String, itemId: String) async throws(SavedListWireError) -> Int {
        await recordListCall("removeListItem")
        throw .gone
    }

    func orderList(listId: String, itemIds: [String], baseVersion: Int) async throws(SavedListWireError) -> Int {
        await recordListCall("orderList")
        throw .gone
    }
}
