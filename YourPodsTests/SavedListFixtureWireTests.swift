import os
import XCTest
@testable import YourPods

/// The real `YourPodsProClient`'s list routes driven against the server's own list
/// fixtures, vendored byte for byte in `Fixtures/` with a `.provenance.json` each. Every request body the client sends is
/// held against the fixture's `canonical` (and is never its `legacySnake`), and every answer the client decodes is the
/// fixture's own bytes under `responses`, so the wire is proven against the contract rather than against what the app
/// meant to send.
///
/// Every call goes through `any SavedListSyncCapable`, the protocol the sync engine calls, so a method that stopped
/// witnessing it could not pass here.
///
/// The list fixtures' endpoints carry the `{id}` template, which `CapturingURLProtocol.assertSentToFixtureEndpoint`
/// compares literally; `assertSentToFixtureEndpoint(_:listId:)` below fills it in first. `list-queue-request.json` and
/// `list-queue-response.json` have no row: iOS never calls `POST /lists/{id}/queue`.
@MainActor
final class SavedListFixtureWireTests: XCTestCase {

    // MARK: - Transport

    private var proClient: YourPodsProClient!
    /// The same client, held as the protocol the sync engine calls.
    private var lists: (any SavedListSyncCapable)!

    override func setUp() async throws {
        try await super.setUp()
        CapturingURLProtocol.reset()
        let real = YourPodsProClient(baseUrl: "https://api.yourpods.app", authProvider: StubAuthProvider(),
                                     session: CapturingURLProtocol.session())
        proClient = real
        lists = real
    }

    override func tearDown() async throws {
        CapturingURLProtocol.reset()
        proClient = nil
        lists = nil
        try await super.tearDown()
    }

    // MARK: - Fixture values

    /// The list `list-put-request.json` creates, and the one `list-response.json` reads.
    private static let listId = "7d1f0c9e-2a4b-4c6d-8e0f-1a2b3c4d5e6f"

    private static let storedMoment = SavedListItem(
        id: "9c2b7d41-6e5f-4a38-b0c9-d8e7f6a5b4c3", kind: "moment",
        podcastUrl: "https://feeds.example.com/the-long-road.xml", episodeUrl: "https://cdn.example.com/412.mp3",
        episodeGuid: "ep-412", title: "412: The Long Road to Fusion", podcastTitle: "The Long Road",
        artUrl: "https://cdn.example.com/long-road.jpg",
        clip: SavedListClip(id: "ultra-moment:3b9e5c1a-72d4-4f08-8a6e-1c4d9b0f2e57", title: "Lasers in, fusion out",
                            startSec: 300, endSec: 360, parts: nil),
        locked: false, refused: false)

    private static let storedEpisode412 = SavedListItem(
        id: "5f0e8a52-9d3c-4b7a-a1e6-3c2d1f0e9b8a", kind: "episode",
        podcastUrl: "https://feeds.example.com/the-long-road.xml", episodeUrl: "https://cdn.example.com/412.mp3",
        episodeGuid: "ep-412", title: "412: The Long Road to Fusion", podcastTitle: "The Long Road",
        artUrl: "https://cdn.example.com/long-road.jpg", clip: nil, locked: false, refused: false)

    private static let storedTopic = SavedListItem(
        id: "e4d3c2b1-a098-4765-8432-1fedcba09876", kind: "topic",
        podcastUrl: "https://feeds.example.com/the-long-road.xml", episodeUrl: "https://cdn.example.com/412.mp3",
        episodeGuid: "ep-412", title: "412: The Long Road to Fusion", podcastTitle: "The Long Road",
        artUrl: "https://cdn.example.com/long-road.jpg",
        clip: SavedListClip(id: "ultra-topic:c1a7e0b2-5d3f-4a96-b8e4-7f2a9d6c4b31", title: "The suite that never ran",
                            startSec: 100, endSec: 2000,
                            parts: [QueueClipPart(startSec: 100, endSec: 400), QueueClipPart(startSec: 1700, endSec: 2000)]),
        locked: false, refused: false)

    /// The item `list-item-add-request.json`'s `canonicalEpisode` adds, as `list-response.json` holds it.
    private static let storedEpisode413 = SavedListItem(
        id: "2a3b4c5d-6e7f-4809-9a1b-2c3d4e5f6071", kind: "episode",
        podcastUrl: "https://feeds.example.com/the-long-road.xml", episodeUrl: "https://cdn.example.com/413.mp3",
        episodeGuid: "ep-413", title: "413: What the Reactor Taught Us", podcastTitle: "The Long Road",
        artUrl: "https://cdn.example.com/long-road.jpg", clip: nil, locked: false, refused: false)

    // MARK: - Fixture access

    private func fixtureObject(_ name: String, _ key: String) throws -> [String: Any] {
        try XCTUnwrap(ServerFixtures.object(name)[key] as? [String: Any], "\(name).json has no \(key) object")
    }

    private func string(_ object: [String: Any], _ key: String) throws -> String {
        try XCTUnwrap(object[key] as? String, "the fixture has no string \(key)")
    }

    /// The answer `key` under the fixture's `responses`: its status, and its body as the server's bytes.
    private func response(_ name: String, _ key: String) throws -> (status: Int, body: Data) {
        let answer = try XCTUnwrap(try fixtureObject(name, "responses")[key] as? [String: Any],
                                   "\(name).json has no responses.\(key)")
        let status = try XCTUnwrap(answer["status"] as? Int, "\(name).json responses.\(key) has no status")
        let body = try XCTUnwrap(answer["body"], "\(name).json responses.\(key) has no body")
        return (status, try JSONSerialization.data(withJSONObject: body))
    }

    /// The body of the answer `key` under the fixture's `responses`, as an object.
    private func responseBody(_ name: String, _ key: String) throws -> [String: Any] {
        let answer = try XCTUnwrap(try fixtureObject(name, "responses")[key] as? [String: Any],
                                   "\(name).json has no responses.\(key)")
        return try XCTUnwrap(answer["body"] as? [String: Any], "\(name).json responses.\(key) has no body object")
    }

    /// Makes the answer `key` under the fixture's `responses` the next answer the client gets.
    private func serve(_ name: String, _ key: String) throws {
        let answer = try response(name, key)
        CapturingURLProtocol.reset(responseBody: answer.body, statusCode: answer.status)
    }

    /// A `201` to the add of `canonicalEpisode`: the item `list-response.json` holds for it (the same id and episode).
    private func storedEpisode413Answer() throws -> Data {
        let items = try XCTUnwrap(ServerFixtures.object("list-response")["items"] as? [[String: Any]],
                                  "list-response.json has no items")
        let stored = try XCTUnwrap(items.first { $0["id"] as? String == Self.storedEpisode413.id },
                                   "list-response.json no longer holds the 413 episode")
        let body: [String: Any] = ["version": 4, "existed": false, "item": stored]
        return try JSONSerialization.data(withJSONObject: body)
    }

    /// The input the engine would send for a fixture body (a `canonical` element, or `canonicalEpisode`). `atTop` is
    /// not part of it: the client adds it.
    private func input(_ body: [String: Any]) throws -> ServerListItemInput {
        let clip = try (body["clip"] as? [String: Any]).map { ServerListItemInput.ClipRef(id: try string($0, "id")) }
        return ServerListItemInput(
            id: try string(body, "id"), podcastUrl: try string(body, "podcastUrl"),
            episodeUrl: try string(body, "episodeUrl"), episodeGuid: body["episodeGuid"] as? String,
            title: try string(body, "title"), podcastTitle: try string(body, "podcastTitle"),
            artUrl: try string(body, "artUrl"), clip: clip)
    }

    /// `clientUpdatedAt` as the engine makes it (`EpisodeAction.isoWithTZFractional`), for the fixture's instant.
    private func engineStamp(_ fixtureStamp: String) throws -> String {
        let date = try XCTUnwrap(EpisodeAction.isoWithTZ.date(from: fixtureStamp) ?? EpisodeAction.isoWithTZFractional.date(from: fixtureStamp),
                                 "\(fixtureStamp) is not an RFC 3339 instant")
        return EpisodeAction.isoWithTZFractional.string(from: date)
    }

    // MARK: - Assertions

    /// What `call` returned; fails the test, naming `method`, when it threw. (A closure literal does not take its typed
    /// throw from the parameter's type, so these helpers take untyped closures; the routes themselves throw
    /// `SavedListWireError` only, by their signatures.)
    private func expectAnswer<T>(_ method: String, file: StaticString = #filePath, line: UInt = #line,
                                 _ call: () async throws -> T) async -> T? {
        do {
            return try await call()
        } catch {
            XCTFail("\(method) threw \(error)", file: file, line: line)
            return nil
        }
    }

    /// The error `call` threw, or nil when it returned.
    private func thrown(file: StaticString = #filePath, line: UInt = #line,
                        _ call: () async throws -> Void) async -> SavedListWireError? {
        do {
            try await call()
            return nil
        } catch let error as SavedListWireError {
            return error
        } catch {
            XCTFail("threw \(error), which is not a SavedListWireError", file: file, line: line)
            return nil
        }
    }

    /// Fails unless request `index` was `httpMethod` to exactly `path`, with no query.
    private func assertSent(_ httpMethod: String, _ path: String, index: Int = 0, from method: String,
                            file: StaticString = #filePath, line: UInt = #line) throws {
        let captured = CapturingURLProtocol.requests
        let request = try XCTUnwrap(captured.indices.contains(index) ? captured[index] : nil,
                                    "\(method) never reached the network (\(captured.count) request(s) captured)",
                                    file: file, line: line)
        XCTAssertEqual(request.method, httpMethod, "\(method): the HTTP method", file: file, line: line)
        XCTAssertEqual(request.path, path, "\(method): the path", file: file, line: line)
        XCTAssertNil(request.query, "\(method): no query", file: file, line: line)
    }

    /// Fails unless request `index` went to the fixture `name`'s endpoint (`METHOD /path`) with its `{id}` filled by
    /// `listId`, verbatim.
    private func assertSentToFixtureEndpoint(_ name: String, listId: String, _ index: Int = 0, from method: String,
                                             file: StaticString = #filePath, line: UInt = #line) throws {
        let endpoint = try XCTUnwrap(ServerFixtures.object(name)["endpoint"] as? String, "\(name).json has no endpoint",
                                     file: file, line: line)
        let parts = endpoint.split(separator: " ", maxSplits: 1).map(String.init)
        guard parts.count == 2, parts[1].contains("{id}") else {
            return XCTFail("\(name).json endpoint is not 'METHOD /path/{id}…': \(endpoint)", file: file, line: line)
        }
        try assertSent(parts[0], parts[1].replacingOccurrences(of: "{id}", with: listId), index: index, from: method,
                       file: file, line: line)
    }

    /// The body is camelCase: it is not the fixture's `legacySnake`, and no key at any depth is snake_case.
    private func assertNotLegacySnake(_ sent: [String: Any], _ name: String,
                                      file: StaticString = #filePath, line: UInt = #line) throws {
        let legacy = try fixtureObject(name, "legacySnake")
        XCTAssertFalse(ServerFixtures.jsonValuesEqual(sent, legacy), "\(name): the client sent legacySnake",
                       file: file, line: line)
        XCTAssertEqual(Self.snakeCaseKeys(in: sent), [], "\(name): the client sent snake_case keys", file: file, line: line)
    }

    private static func snakeCaseKeys(in value: Any) -> [String] {
        switch value {
        case let object as [String: Any]:
            return object.flatMap { key, nested in (key.contains("_") ? [key] : []) + snakeCaseKeys(in: nested) }.sorted()
        case let array as [Any]:
            return array.flatMap { snakeCaseKeys(in: $0) }
        default:
            return []
        }
    }

    // MARK: - Requests: PUT /lists/{id}

    /// The create of `list-put-request.json`: three elements (an episode, a topic, a moment), sent exactly as `canonical`,
    /// element for element. The episode has no `clip` key; `clientUpdatedAt` is the engine's fractional form of the
    /// fixture's instant, sent verbatim.
    func test_putCreate_sendsTheFixturesCanonical() async throws {
        let body = try fixtureObject("list-put-request", "canonical")
        let elements = try XCTUnwrap(body["items"] as? [[String: Any]], "list-put-request.json canonical has no items")
        XCTAssertEqual(elements.count, 3)
        let name = try string(body, "name")
        let stamp = try engineStamp(try string(body, "clientUpdatedAt"))
        let items = try elements.map(input)
        try serve("list-put-request", "created")

        _ = await expectAnswer("putList(id:name:clientUpdatedAt:items:)") {
            try await lists.putList(id: Self.listId, name: name, clientUpdatedAt: stamp, items: items)
        }

        let sent = try CapturingURLProtocol.sentObject(from: "putList(id:name:clientUpdatedAt:items:)")
        try assertSentToFixtureEndpoint("list-put-request", listId: Self.listId, from: "putList(id:name:clientUpdatedAt:items:)")
        ServerFixtures.assertMatchesCanonical(sent, body, instantKeys: ["clientUpdatedAt"])
        XCTAssertEqual(sent["clientUpdatedAt"] as? String, stamp, "the stamp is sent as the caller made it")
        try assertNotLegacySnake(sent, "list-put-request")
    }

    /// `canonicalRename`: a name and a stamp, and no `items` key at all.
    func test_putRename_sendsCanonicalRename_withoutItems() async throws {
        let body = try fixtureObject("list-put-request", "canonicalRename")
        let name = try string(body, "name")
        let stamp = try engineStamp(try string(body, "clientUpdatedAt"))
        try serve("list-put-request", "renamed")

        let answer = await expectAnswer("putList(id:name:clientUpdatedAt:items:)") {
            try await lists.putList(id: Self.listId, name: name, clientUpdatedAt: stamp, items: nil)
        }

        let sent = try CapturingURLProtocol.sentObject(from: "putList(id:name:clientUpdatedAt:items:)")
        try assertSentToFixtureEndpoint("list-put-request", listId: Self.listId, from: "putList(id:name:clientUpdatedAt:items:)")
        ServerFixtures.assertMatchesCanonical(sent, body, instantKeys: ["clientUpdatedAt"])
        XCTAssertFalse(sent.keys.contains("items"), "a rename sends no items key")
        try assertNotLegacySnake(sent, "list-put-request")
        XCTAssertEqual(answer, ServerListPutAnswer(created: false, version: 2, name: "Fusion", itemCount: 2, refused: [], merged: []))
    }

    // MARK: - Requests: POST /lists/{id}/items

    /// `canonicalEpisode`, exactly: `atTop` is the JSON boolean `false`, and `POST /queue/add`'s `addToTop` is never sent
    /// (the handler would ignore it).
    func test_addItem_sendsCanonicalEpisode_withAtTopFalse_andNoAddToTop() async throws {
        let body = try fixtureObject("list-item-add-request", "canonicalEpisode")
        let item = try input(body)
        CapturingURLProtocol.reset(responseBody: try storedEpisode413Answer(), statusCode: 201)

        _ = await expectAnswer("addListItem(listId:item:)") {
            try await lists.addListItem(listId: Self.listId, item: item)
        }

        let sent = try CapturingURLProtocol.sentObject(from: "addListItem(listId:item:)")
        try assertSentToFixtureEndpoint("list-item-add-request", listId: Self.listId, from: "addListItem(listId:item:)")
        ServerFixtures.assertMatchesCanonical(sent, body)
        XCTAssertFalse(sent.keys.contains("addToTop"), "the list add's top flag is atTop, never addToTop")
        let atTop = try XCTUnwrap(sent["atTop"] as? NSNumber, "atTop is sent")
        XCTAssertTrue(ServerFixtures.isJSONBoolean(atTop), "atTop is a JSON boolean")
        XCTAssertEqual(atTop.boolValue, false, "iOS always adds at the end")
        try assertNotLegacySnake(sent, "list-item-add-request")
    }

    /// An item with no guid sends `"episodeGuid": null`: the key is present, never omitted and never `""`.
    func test_addItem_nilGuid_encodesNull() async throws {
        var body = try fixtureObject("list-item-add-request", "canonicalEpisode")
        body["episodeGuid"] = NSNull()
        let item = try input(body)
        XCTAssertNil(item.episodeGuid)
        CapturingURLProtocol.reset(responseBody: try storedEpisode413Answer(), statusCode: 201)

        _ = await expectAnswer("addListItem(listId:item:)") {
            try await lists.addListItem(listId: Self.listId, item: item)
        }

        let sent = try CapturingURLProtocol.sentObject(from: "addListItem(listId:item:)")
        XCTAssertTrue(sent.keys.contains("episodeGuid"), "the guid key is present")
        XCTAssertTrue(sent["episodeGuid"] is NSNull, "a missing guid is sent as null, got \(String(describing: sent["episodeGuid"]))")
        ServerFixtures.assertMatchesCanonical(sent, body)
    }

    // MARK: - Requests: POST /lists/{id}/order

    /// `canonical` exactly, and the answer's version.
    func test_order_sendsCanonical() async throws {
        let body = try fixtureObject("list-order-request", "canonical")
        let itemIds = try XCTUnwrap(body["itemIds"] as? [String], "list-order-request.json canonical has no itemIds")
        let baseVersion = try XCTUnwrap(body["baseVersion"] as? Int, "list-order-request.json canonical has no baseVersion")
        try serve("list-order-request", "reordered")

        let version = await expectAnswer("orderList(listId:itemIds:baseVersion:)") {
            try await lists.orderList(listId: Self.listId, itemIds: itemIds, baseVersion: baseVersion)
        }

        let sent = try CapturingURLProtocol.sentObject(from: "orderList(listId:itemIds:baseVersion:)")
        try assertSentToFixtureEndpoint("list-order-request", listId: Self.listId, from: "orderList(listId:itemIds:baseVersion:)")
        ServerFixtures.assertMatchesCanonical(sent, body)
        try assertNotLegacySnake(sent, "list-order-request")
        XCTAssertEqual(version, try responseBody("list-order-request", "reordered")["version"] as? Int)
    }

    // MARK: - Requests: the two DELETE routes (no body, no fixture)

    /// `DELETE /lists/{id}` answers `204` with no body; `DELETE /lists/{id}/items/{itemId}` answers `{version}`. Both ids
    /// go into the path as given.
    func test_deleteRoutes_sendNoBody_toTheirPaths() async throws {
        CapturingURLProtocol.reset(responseBody: Data(), statusCode: 204)
        let deleteError = await thrown { try await lists.deleteList(id: Self.listId) }
        XCTAssertNil(deleteError, "a 204 is a delete")
        try assertSent("DELETE", "/api/yourpods/lists/\(Self.listId)", from: "deleteList(id:)")
        XCTAssertEqual(try CapturingURLProtocol.sentBody(from: "deleteList(id:)"), Data(), "a delete sends no body")

        CapturingURLProtocol.reset(responseBody: Data(#"{"version":3}"#.utf8), statusCode: 200)
        let version = await expectAnswer("removeListItem(listId:itemId:)") {
            try await lists.removeListItem(listId: Self.listId, itemId: Self.storedTopic.id)
        }
        try assertSent("DELETE", "/api/yourpods/lists/\(Self.listId)/items/\(Self.storedTopic.id)", from: "removeListItem(listId:itemId:)")
        XCTAssertEqual(try CapturingURLProtocol.sentBody(from: "removeListItem(listId:itemId:)"), Data(), "a remove sends no body")
        XCTAssertEqual(version, 3)
    }

    // MARK: - Answers: PUT

    /// `createdMerged`: a `201` with one refused element and one merged element, both read through.
    func test_put201_isCreated_withRefusedAndMerged() async throws {
        let fixture = try responseBody("list-put-request", "createdMerged")
        let merged = try XCTUnwrap(fixture["merged"] as? [[String: String]], "createdMerged has no merged array")
        XCTAssertFalse(merged.isEmpty, "createdMerged must merge something, or this test proves nothing about merged")
        let expected = ServerListPutAnswer(
            created: true, version: try XCTUnwrap(fixture["version"] as? Int), name: try string(fixture, "name"),
            itemCount: try XCTUnwrap(fixture["itemCount"] as? Int), refused: try XCTUnwrap(fixture["refused"] as? [String]),
            merged: try merged.map { .init(id: try XCTUnwrap($0["id"]), into: try XCTUnwrap($0["into"])) })
        XCTAssertFalse(expected.refused.isEmpty, "createdMerged refuses something")
        try serve("list-put-request", "createdMerged")

        let answer = await expectAnswer("putList(id:name:clientUpdatedAt:items:)") {
            try await lists.putList(id: "c3b2a190-8f7e-4d6c-b5a4-39281706f5e4", name: expected.name,
                                    clientUpdatedAt: "2026-11-01T09:30:00.000Z", items: [])
        }

        XCTAssertEqual(answer, expected)
    }

    /// `replayedCreate`: a `200` to a create is not a create (the caller must read the list), with empty `refused` and
    /// `merged`.
    func test_put200_isNotCreated() async throws {
        try serve("list-put-request", "replayedCreate")

        let answer = await expectAnswer("putList(id:name:clientUpdatedAt:items:)") {
            try await lists.putList(id: Self.listId, name: "Fusion, start to finish",
                                    clientUpdatedAt: "2026-11-01T09:30:00.000Z", items: [])
        }

        XCTAssertEqual(answer, ServerListPutAnswer(created: false, version: 1, name: "Fusion, start to finish",
                                                   itemCount: 2, refused: [], merged: []))
    }

    // MARK: - Answers: POST /lists/{id}/items

    /// `created` (`201`, `existed: false`) and `existed` (`200`, `existed: true`) both carry the stored item, decoded
    /// whole: its clip, `locked` as sent, and `refused` false (the wire never carries it).
    func test_add201_and200_decodeTheStoredItem() async throws {
        let item = try input(try fixtureObject("list-item-add-request", "canonical"))
        for (key, existed) in [("created", false), ("existed", true)] {
            try serve("list-item-add-request", key)

            let answer = await expectAnswer("addListItem(listId:item:) answered \(key)") {
                try await lists.addListItem(listId: Self.listId, item: item)
            }

            XCTAssertEqual(answer, ServerListAddAnswer(version: 2, existed: existed, item: Self.storedMoment), key)
        }
    }

    // MARK: - Answers: GET

    /// `lists-response.json`: two lists and a tombstone, times kept as the server wrote them.
    func test_fetchLists_decodesListsResponse() async throws {
        CapturingURLProtocol.reset(responseBody: try ServerFixtures.data("lists-response"), statusCode: 200)

        let index = await expectAnswer("fetchLists()") { try await lists.fetchLists() }

        try assertSent("GET", "/api/yourpods/lists", from: "fetchLists()")
        XCTAssertEqual(index, ServerListIndex(
            lists: [
                ServerListSummary(id: Self.listId, name: "Fusion, start to finish", version: 1, itemCount: 2,
                                  updatedAt: "2026-11-17T18:04:11.482913Z"),
                ServerListSummary(id: "c3b2a190-8f7e-4d6c-b5a4-39281706f5e4", name: "For the drive", version: 1,
                                  itemCount: 0, updatedAt: "2026-11-17T18:05:02.107455Z"),
            ],
            deleted: [.init(id: "0b6a5d4c-3e2f-4a1b-9c8d-7e6f5a4b3c2d", deletedAt: "2026-11-17T18:05:40.220318Z")],
            timestamp: "2026-11-17T18:06:00.000000Z"))
    }

    /// `list-response.json` (a moment, an episode, a topic and an episode) plus one test-local item a later server might
    /// send: an unknown `kind`, a `null` guid and a key this build does not know. Every item decodes, in order; the unknown
    /// kind is kept as sent, and `refused` is false on all of them.
    func test_fetchList_decodesListResponse_keepsUnknownKindAndNullGuid() async throws {
        var body = try ServerFixtures.object("list-response")
        var items = try XCTUnwrap(body["items"] as? [[String: Any]], "list-response.json has no items")
        items.append([
            "id": "0f1e2d3c-4b5a-4968-8776-655443322110", "kind": "playlist-folder",
            "podcastUrl": "https://feeds.example.com/the-long-road.xml", "episodeUrl": "https://cdn.example.com/415.mp3",
            "episodeGuid": NSNull(), "title": "", "podcastTitle": "", "artUrl": "", "locked": false,
            "folderColor": "teal",
        ])
        body["items"] = items
        CapturingURLProtocol.reset(responseBody: try JSONSerialization.data(withJSONObject: body), statusCode: 200)

        let list = await expectAnswer("fetchList(id:)") { try await lists.fetchList(id: Self.listId) }

        try assertSent("GET", "/api/yourpods/lists/\(Self.listId)", from: "fetchList(id:)")
        let unknown = SavedListItem(
            id: "0f1e2d3c-4b5a-4968-8776-655443322110", kind: "playlist-folder",
            podcastUrl: "https://feeds.example.com/the-long-road.xml", episodeUrl: "https://cdn.example.com/415.mp3",
            episodeGuid: nil, title: "", podcastTitle: "", artUrl: "", clip: nil, locked: false, refused: false)
        XCTAssertEqual(list, ServerList(
            id: Self.listId, name: "Fusion, start to finish", version: 3, updatedAt: "2026-11-17T18:07:26.915004Z",
            items: [Self.storedMoment, Self.storedEpisode412, Self.storedTopic, Self.storedEpisode413, unknown]))
    }

    // MARK: - Answers: the reorder's 409

    /// `list-order-conflict-response.json`: the `409` carries the current list, which the error hands to the caller.
    func test_order409_carriesTheConflictList() async throws {
        CapturingURLProtocol.reset(responseBody: try ServerFixtures.data("list-order-conflict-response"), statusCode: 409)

        let error = await thrown {
            _ = try await lists.orderList(listId: Self.listId, itemIds: [Self.storedEpisode412.id], baseVersion: 4)
        }

        guard case .versionConflict(let list) = error else {
            return XCTFail("a 409 list_version_conflict is .versionConflict, got \(String(describing: error))")
        }
        XCTAssertEqual(list.id, Self.listId)
        XCTAssertEqual(list.name, "Fusion")
        XCTAssertEqual(list.version, 5)
        XCTAssertEqual(list.updatedAt, "2026-11-17T18:09:03.551870Z")
        XCTAssertEqual(list.items.map(\.id), [Self.storedEpisode412.id, Self.storedEpisode413.id,
                                              "6b7c8d9e-0f1a-4b2c-8d3e-4f5a6b7c8d9e"])
        XCTAssertEqual(list.items.first, Self.storedEpisode412)
    }

    // MARK: - Errors

    /// The route a row of the error table calls.
    private enum Route: String {
        case fetchLists, fetchList, put, delete, add, remove, order
    }

    private func call(_ route: Route, on client: any SavedListSyncCapable) async throws(SavedListWireError) {
        switch route {
        case .fetchLists:
            _ = try await client.fetchLists()
        case .fetchList:
            _ = try await client.fetchList(id: Self.listId)
        case .put:
            _ = try await client.putList(id: Self.listId, name: "Fusion", clientUpdatedAt: "2026-11-02T08:00:00.000Z",
                                         items: nil)
        case .delete:
            try await client.deleteList(id: Self.listId)
        case .add:
            let item = ServerListItemInput(
                id: Self.storedEpisode413.id, podcastUrl: Self.storedEpisode413.podcastUrl,
                episodeUrl: Self.storedEpisode413.episodeUrl, episodeGuid: Self.storedEpisode413.episodeGuid,
                title: Self.storedEpisode413.title, podcastTitle: Self.storedEpisode413.podcastTitle,
                artUrl: Self.storedEpisode413.artUrl, clip: nil)
            _ = try await client.addListItem(listId: Self.listId, item: item)
        case .remove:
            _ = try await client.removeListItem(listId: Self.listId, itemId: Self.storedTopic.id)
        case .order:
            _ = try await client.orderList(listId: Self.listId, itemIds: [Self.storedEpisode412.id], baseVersion: 4)
        }
    }

    /// Every list refusal maps to its case, drawn from the fixtures' own `responses` where one exists. A `410` is gone
    /// whatever its body; a `404` without a list word (a server that does not mount the route) is not gone; any `400` is
    /// `.invalid` with the word, and `PUT`'s `invalid_item` carries `index` and, only when the id parsed, `itemId`. A failure
    /// every further request would meet (`YourPodsProError.isSystemic`: a `429`, a `5xx`, a locked account, a sign-in token
    /// that cannot be refreshed) is `.systemic`; every other status, and the network, is `.failed`. Each status row
    /// checks exactly one request went out, so a `.failed` row cannot pass for a method that never sent.
    func test_errorMapping_table() async throws {
        let rows: [(why: String, route: Route, answer: (status: Int, body: Data)?, expected: SavedListWireError)] = [
            ("404 list_not_found on an add", .add, try response("list-item-add-request", "listNotFound"), .gone),
            ("404 list_not_found on a read", .fetchList, try response("list-item-add-request", "listNotFound"), .gone),
            ("410 list_deleted on a put", .put, try response("list-put-request", "listDeleted"), .gone),
            ("410 list_deleted on an add", .add, try response("list-item-add-request", "listDeleted"), .gone),
            ("410 with an empty body on a remove", .remove, (410, Data()), .gone),
            ("404 clip not found (with a space) on an add", .add, try response("list-item-add-request", "clipNotFound"),
             .clipNotFound),
            ("a bare 404: the router's plain text, no list word", .fetchLists, (404, Data("404 page not found\n".utf8)),
             .failed),
            ("409 list_full on an add", .add, try response("list-item-add-request", "listFull"), .listFull),
            ("409 list_limit on a put", .put, try response("list-put-request", "listLimit"), .listLimit),
            ("400 invalid_item with an index and no itemId (invalidItemNoId)", .put,
             try response("list-put-request", "invalidItemNoId"), .invalid(word: "invalid_item", index: 0, itemId: nil)),
            ("400 invalid_item with an index and an itemId (invalidItem)", .put, try response("list-put-request", "invalidItem"),
             .invalid(word: "invalid_item", index: 1, itemId: "e4d3c2b1-a098-4765-8432-1fedcba09876")),
            ("400 invalid_name", .put, try response("list-put-request", "invalidName"),
             .invalid(word: "invalid_name", index: nil, itemId: nil)),
            ("400 base_version_required on a reorder", .order, try response("list-order-request", "baseVersionRequired"),
             .invalid(word: "base_version_required", index: nil, itemId: nil)),
            ("402: the Pro paywall is no list refusal", .fetchLists,
             (402, Data(#"{"error":"Pro subscription required","action":"payment_required","accountTier":"sync","requiredTier":"pro"}"#.utf8)),
             .failed),
            ("500 internal error", .order, (500, Data(#"{"error":"internal error"}"#.utf8)), .systemic),
            ("503: the server is failing", .fetchList, (503, Data("Service Unavailable\n".utf8)), .systemic),
            ("429: the household's per-IP bucket is empty", .add, (429, Data("Too Many Requests\n".utf8)), .systemic),
            ("403 account pending: the account is locked", .put, (403, Data(#"{"error":"account pending"}"#.utf8)), .systemic),
            ("a URLError: the phone is offline", .fetchLists, nil, .failed),
        ]
        let offline = YourPodsProClient(baseUrl: "https://api.yourpods.app", authProvider: StubAuthProvider(),
                                        session: OfflineURLProtocol.session())

        for row in rows {
            let client: any SavedListSyncCapable
            if let answer = row.answer {
                CapturingURLProtocol.reset(responseBody: answer.body, statusCode: answer.status)
                client = lists
            } else {
                CapturingURLProtocol.reset()
                client = offline
            }

            let error = await thrown { try await call(row.route, on: client) }

            XCTAssertEqual(error, row.expected, row.why)
            XCTAssertEqual(CapturingURLProtocol.requests.count, row.answer == nil ? 0 : 1, "\(row.why): requests sent")
        }

        // The last row: a 401 whose forced token refresh fails offline. `send` throws `sessionRefreshFailed` before any
        // status is read, and every further request would meet it.
        CapturingURLProtocol.reset(responseBody: Data(), statusCode: 401)
        let refreshFails = YourPodsProClient(baseUrl: "https://api.yourpods.app", authProvider: OfflineRefreshAuth(),
                                             session: CapturingURLProtocol.session())
        let error = await thrown { try await call(.fetchList, on: refreshFails) }
        XCTAssertEqual(error, .systemic, "a 401 whose forced token refresh fails")
        XCTAssertEqual(CapturingURLProtocol.requests.count, 1, "a 401 whose forced token refresh fails: requests sent")
    }

    /// A `429` is `.systemic` and still pauses sync: the answer goes through `validateResponse` with the list route's path,
    /// so `rateLimitHook` is told, as for every other sync route.
    func test_429_isSystemic_andStillReportsTheRateLimit() async throws {
        let reports = OSAllocatedUnfairLock(initialState: [Int]())
        proClient.rateLimitHook.set { seconds in reports.withLock { $0.append(seconds) } }
        CapturingURLProtocol.reset(responseBody: Data("Too Many Requests\n".utf8), statusCode: 429)

        let error = await thrown { _ = try await lists.fetchLists() }

        XCTAssertEqual(error, .systemic)
        XCTAssertEqual(reports.withLock { $0.count }, 1, "the 429 reached validateResponse and paused sync")
    }

    // MARK: - SavedListItem decoding: the wire and the files

    /// A row of a kind this build does not know is "a row a client keeps". A later
    /// server's kind may carry a clip of another shape. That clip reads as no clip, so the row decodes, and so does the
    /// list that holds it, which would otherwise fail every pass and never be pulled. A moment's or topic's clip is still
    /// read strictly (the control row): a broken one is no playable row.
    func test_item_unfamiliarClipOfAnUnknownKind_readsAsNoClip_andTheListStillDecodes() throws {
        let oddClip: [String: Any] = ["folderId": "f-1", "color": "teal"]
        var body = try ServerFixtures.object("list-response")
        var items = try XCTUnwrap(body["items"] as? [[String: Any]], "list-response.json has no items")
        let moment = try XCTUnwrap(items.first, "list-response.json has no items")
        XCTAssertEqual(moment["kind"] as? String, "moment", "precondition: the fixture's first item is a moment")
        var folder = moment
        folder["id"] = "0f1e2d3c-4b5a-4968-8776-655443322110"
        folder["kind"] = "playlist-folder"
        folder["clip"] = oddClip
        items.append(folder)
        body["items"] = items

        let list = try XCTUnwrap(try? JSONDecoder().decode(ServerList.self, from: JSONSerialization.data(withJSONObject: body)),
                                 "one unfamiliar clip made the whole list undecodable")
        XCTAssertEqual(list.items.count, items.count, "every item is kept")
        XCTAssertEqual(list.items.last?.kind, "playlist-folder")
        XCTAssertNil(list.items.last?.clip, "the unfamiliar clip reads as no clip")
        XCTAssertEqual(list.items.first, Self.storedMoment, "the known rows read as before")

        let rows: [(kind: String, decodes: Bool)] = [
            ("playlist-folder", true),
            ("episode", true),
            ("the control: moment", false),
            ("the control: topic", false),
        ]
        for row in rows {
            var item = moment
            item["kind"] = row.kind.replacingOccurrences(of: "the control: ", with: "")
            item["clip"] = oddClip
            let decoded = try? JSONDecoder().decode(SavedListItem.self, from: JSONSerialization.data(withJSONObject: item))
            XCTAssertEqual(decoded != nil, row.decodes, "[\(row.kind)] an unfamiliar clip")
            if row.decodes { XCTAssertNil(decoded?.clip, "[\(row.kind)] reads as no clip") }
        }
    }

    /// The wire never carries `refused`, so a wire item decodes with `refused` false. The files do carry it, and a
    /// `refused: true` written by the synthesized encoder reads back true.
    func test_item_wireWithoutRefusedIsFalse_andAFilesRefusedSurvives() throws {
        let items = try XCTUnwrap(ServerFixtures.object("list-response")["items"] as? [[String: Any]],
                                  "list-response.json has no items")
        let wireItem = try JSONSerialization.data(withJSONObject: try XCTUnwrap(items.first))
        let decoded = try XCTUnwrap(try? JSONDecoder().decode(SavedListItem.self, from: wireItem),
                                    "a wire item, which has no refused key, does not decode")
        XCTAssertEqual(decoded, Self.storedMoment)

        var refused = decoded
        refused.refused = true
        let file = try JSONEncoder().encode(refused)
        XCTAssertEqual(try JSONDecoder().decode(SavedListItem.self, from: file), refused, "a file's refused: true is kept")
    }
}

/// A sign-in whose cached token the server refuses and whose forced refresh fails offline, so `send` throws
/// `sessionRefreshFailed` after a `401`.
private struct OfflineRefreshAuth: AuthProvider {
    var isAuthenticated: Bool { true }
    var currentUserEmail: String? { nil }
    func signIn(email: String, password: String) async throws -> String { "cached" }
    func createUser(email: String, password: String) async throws -> String { "cached" }
    func getValidToken() async throws -> String { "cached" }
    func getValidToken(forcingRefresh: Bool) async throws -> String {
        guard forcingRefresh else { return "cached" }
        throw AuthProviderError.networkError(underlying: URLError(.notConnectedToInternet))
    }
    func signOut() async {}
}

/// A transport that never answers: every request fails with `URLError(.notConnectedToInternet)`, as on a phone offline.
private final class OfflineURLProtocol: URLProtocol {
    static func session() -> URLSession {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [OfflineURLProtocol.self]
        return URLSession(configuration: configuration)
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        client?.urlProtocol(self, didFailWithError: URLError(.notConnectedToInternet))
    }

    override func stopLoading() {}
}
