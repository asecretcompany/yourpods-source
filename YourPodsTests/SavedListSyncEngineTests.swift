import os
import XCTest
@testable import YourPods

/// The saved-list sync engine against `FakeListServer`, which keeps one account's lists
/// as the server does. Each test works in its own temp directory and never sleeps: a pass is awaited, a background
/// pass is awaited with `waitUntilIdle()`, and a test that edits while a request is out suspends the fake on a
/// scripted step and waits for it with a bounded expectation.
@MainActor
final class SavedListSyncEngineTests: XCTestCase {

    private let account = "listener@example.com"
    private var directory: URL!
    private var library: SavedListLibrary!
    private var server: FakeListServer!
    private var engine: SavedListSyncEngine!
    private var servers: [FakeListServer] = []
    private var tick = 0
    private var accountIsCurrent = true

    override func setUp() async throws {
        try await super.setUp()
        directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("saved-list-sync-\(UUID().uuidString)", isDirectory: true)
        tick = 0
        accountIsCurrent = true
        servers = []
        library = SavedListLibrary(store: SavedListFileStore(directory: directory),
                                   now: { [unowned self] in self.nextDate() })
        await library.load()
        server = makeServer()
        engine = makeEngine()
    }

    override func tearDown() async throws {
        for server in servers { server.resume() }
        await engine?.waitUntilIdle()
        await library?.flushPendingWrites()
        try? FileManager.default.removeItem(at: directory)
        engine = nil
        library = nil
        server = nil
        servers = []
        directory = nil
        try await super.tearDown()
    }

    // MARK: - Helpers

    /// A clock that moves one second on every read, shared by the library and the engine.
    private func nextDate() -> Date {
        tick += 1
        return Date(timeIntervalSinceReferenceDate: 800_000_000 + Double(tick))
    }

    /// Before every clock reading: a base applied at this time is older than any pass's index.
    private let longAgo = Date(timeIntervalSinceReferenceDate: 1)

    private func makeServer() -> FakeListServer {
        let made = FakeListServer()
        servers.append(made)
        return made
    }

    private func makeEngine(sleep: (@Sendable (Duration) async throws -> Void)? = nil) -> SavedListSyncEngine {
        guard let sleep else {
            return SavedListSyncEngine(library: library, now: { [unowned self] in self.nextDate() }, debounce: .zero)
        }
        return SavedListSyncEngine(library: library, now: { [unowned self] in self.nextDate() }, debounce: .zero,
                                   sleep: sleep)
    }

    /// One pass for `account` (the test's own by default) against `server` (the test's own by default).
    private func pass(_ target: FakeListServer? = nil, account: String? = nil) async {
        await engine.sync(using: target ?? server, account: account ?? self.account,
                          isCurrent: { [unowned self] in self.accountIsCurrent })
    }

    /// A gate that is open for the test's account and server.
    private func openGate() {
        engine.gate = { [unowned self] in (client: self.server, account: self.account, isCurrent: { true }) }
    }

    private func episode(_ n: Int, title: String? = nil) -> SavedListItemDraft {
        SavedListItemDraft(podcastUrl: "https://feed.example/rss", episodeUrl: "https://cdn.example/ep-\(n).mp3",
                           episodeGuid: "guid-\(n)", title: title ?? "Episode \(n)", podcastTitle: "Show",
                           artUrl: "https://cdn.example/art.jpg", clip: nil)
    }

    /// Moment `n` of episode `ep`.
    private func moment(_ n: Int, of ep: Int) -> SavedListItemDraft {
        var draft = episode(ep)
        draft.clip = SavedListClip(id: "ultra-moment:00000000-0000-4000-8000-\(String(format: "%012d", n))",
                                   title: "A moment", startSec: 10, endSec: 70, parts: nil)
        return draft
    }

    /// Episode `n` as the server holds it under its own item id (another device added it).
    private func serverItem(_ n: Int) -> SavedListItem {
        let draft = episode(n)
        return SavedListItem(id: "5e5e5e5e-0000-4000-8000-\(String(format: "%012d", n))", kind: "episode",
                             podcastUrl: draft.podcastUrl, episodeUrl: draft.episodeUrl, episodeGuid: draft.episodeGuid,
                             title: draft.title, podcastTitle: draft.podcastTitle, artUrl: draft.artUrl, clip: nil,
                             locked: false, refused: false)
    }

    /// A list made through the library and synced with `account` at `version`: the server holds the same copy (unless
    /// `onServer` is false), and the device's base names it, applied long ago.
    private func syncedList(_ name: String, items: [Int], account: String? = nil, on target: FakeListServer? = nil,
                            version: Int = 1, onServer: Bool = true) throws -> SavedList {
        var list = try library.create(name: name, drafts: items.map { episode($0) })
        list.bases[account ?? self.account] = SavedListBase(version: version, name: name,
                                                            itemIds: list.items.map(\.id), appliedAt: longAgo)
        library.apply(list)
        if onServer {
            (target ?? server).seed(id: list.id, name: name, version: version, items: list.items)
        }
        return list
    }

    private func record(_ id: String) -> SavedList? {
        library.allRecords().first { $0.id == id }
    }

    private func stamp(_ date: Date) -> String {
        EpisodeAction.isoWithTZFractional.string(from: date)
    }

    private func rowKey(_ item: SavedListItem) -> String {
        SavedListRules.rowKey(episodeUrl: item.episodeUrl, clipId: item.clip?.id)
    }

    /// An expectation the fake fulfils when a call reaches a `.suspend` step. Waited on with a bound, so a pass that
    /// never reaches the step fails the test instead of hanging the run.
    private func suspension(of target: FakeListServer) -> XCTestExpectation {
        let reached = expectation(description: "the fake reached its suspend step")
        target.onSuspend = { reached.fulfill() }
        return reached
    }

    private func puts(_ target: FakeListServer) -> [FakeListServer.Call] {
        target.calls.filter { if case .put = $0 { true } else { false } }
    }

    private func puts(_ target: FakeListServer, of id: String) -> Int {
        target.calls.filter { if case .put(id, _, _, _) = $0 { true } else { false } }.count
    }

    // MARK: - Uploading and pulling

    func test_firstPass_uploadsLocalLists_withItems() async throws {
        let morning = try library.create(name: "Morning", drafts: [episode(1), episode(2)])
        let evening = try library.create(name: "Evening", drafts: [episode(3)])

        await pass()

        XCTAssertEqual(server.calls, [
            .fetchLists,
            .put(id: morning.id, name: "Morning", clientUpdatedAt: stamp(morning.namedAt),
                 itemIds: morning.items.map(\.id)),
            .put(id: evening.id, name: "Evening", clientUpdatedAt: stamp(evening.namedAt),
                 itemIds: evening.items.map(\.id)),
        ])
        XCTAssertEqual(server.lists[morning.id]?.items, morning.items)
        XCTAssertEqual(record(morning.id)?.items, morning.items)
        XCTAssertEqual(record(morning.id)?.bases[account]?.itemIds, morning.items.map(\.id))
        XCTAssertEqual(record(morning.id)?.bases[account]?.version, 1)
        XCTAssertEqual(record(morning.id)?.bases[account]?.name, "Morning")
        XCTAssertNil(record(morning.id)?.createSentTo, "the applied base clears the create marker")
        XCTAssertEqual(record(evening.id)?.bases[account]?.itemIds, evening.items.map(\.id))

        await pass()
        XCTAssertEqual(server.calls.count, 4, "a second pass only reads the index")
    }

    func test_firstPass_pullsServerListsTheDeviceLacks() async throws {
        let first = "aaaaaaaa-0000-4000-8000-000000000001"
        let second = "aaaaaaaa-0000-4000-8000-000000000002"
        server.seed(id: first, name: "From the web", version: 4, items: [serverItem(1), serverItem(2)])
        server.seed(id: second, name: "Empty", version: 1, items: [])

        await pass()

        XCTAssertEqual(library.lists.map(\.id), [first, second], "pulled in the server's order")
        let pulled = try XCTUnwrap(record(first))
        XCTAssertEqual(pulled.name, "From the web")
        XCTAssertEqual(pulled.items, [serverItem(1), serverItem(2)])
        XCTAssertEqual(pulled.bases[account]?.version, 4)
        XCTAssertEqual(pulled.bases[account]?.name, "From the web")
        XCTAssertEqual(pulled.bases[account]?.itemIds, [serverItem(1).id, serverItem(2).id])
        XCTAssertFalse(pulled.deletedLocally || pulled.needsReread || pulled.uploadBlocked)
        XCTAssertEqual(server.calls, [.fetchLists, .fetchList(first), .fetchList(second)])

        await pass()
        XCTAssertEqual(server.calls.count, 4, "nothing changed: a second pass only reads the index")
    }

    /// A pulled list's `namedAt` is the server's `updatedAt`, which carries microseconds; an unreadable one is
    /// now.
    func test_namedAt_isParsedFromTheServersUpdatedAt() {
        let rows: [(raw: String, expected: Date?)] = [
            ("2026-11-17T18:07:26.915004Z", Date(timeIntervalSince1970: 1_794_938_846.915)),
            ("2026-11-17T18:04:11Z", Date(timeIntervalSince1970: 1_794_938_651)),
            ("not a time", nil),
            ("", nil),
        ]
        for row in rows {
            let parsed = SavedListSyncEngine.namedAt(fromServerTime: row.raw)
            guard let expected = row.expected else {
                XCTAssertNil(parsed, row.raw)
                continue
            }
            guard let parsed else {
                XCTFail("\(row.raw) did not parse")
                continue
            }
            XCTAssertEqual(parsed.timeIntervalSince1970, expected.timeIntervalSince1970, accuracy: 0.001, row.raw)
        }
    }

    func test_pulledList_namedAtIsTheServersUpdatedAt_orNowWhenUnreadable() async throws {
        let readable = "aaaaaaaa-0000-4000-8000-000000000001"
        let unreadable = "aaaaaaaa-0000-4000-8000-000000000002"
        server.seed(id: readable, name: "Fixture time", items: [], updatedAt: "2026-11-17T18:07:26.915004Z")
        server.seed(id: unreadable, name: "Garbled time", items: [], updatedAt: "yesterday")

        await pass()

        let named = try XCTUnwrap(record(readable)?.namedAt)
        XCTAssertEqual(named.timeIntervalSince1970, 1_794_938_846.915, accuracy: 0.001)
        let fallback = try XCTUnwrap(record(unreadable)?.namedAt)
        XCTAssertGreaterThan(fallback, Date(timeIntervalSinceReferenceDate: 800_000_000), "the engine's now()")
    }

    // MARK: - A lost 201

    func test_lostCreate_replaysSameIdsAndStamp_thenReadsAndReconciles() async throws {
        let list = try library.create(name: "Mine", drafts: [episode(1), episode(2)])
        // The first create lands only after the next index read, and its answer is lost.
        server.script(.put, .landsLate)

        await pass()
        XCTAssertNil(record(list.id)?.bases[account], "nothing is known while the answer is lost")
        XCTAssertEqual(record(list.id)?.createSentTo, [account], "but the create may have landed")
        XCTAssertEqual(puts(server).count, 1)

        await pass()

        let sent = puts(server)
        XCTAssertEqual(sent.count, 2)
        XCTAssertEqual(sent.first, sent.last, "the replay carries the same list id, item ids, name and clientUpdatedAt")
        XCTAssertEqual(sent.first, .put(id: list.id, name: "Mine", clientUpdatedAt: stamp(list.namedAt),
                                        itemIds: list.items.map(\.id)))
        XCTAssertTrue(server.calls.contains(.fetchList(list.id)), "a 200 to a create is read")
        XCTAssertEqual(server.lists[list.id]?.items.map(\.id), list.items.map(\.id), "nothing is duplicated")
        XCTAssertEqual(record(list.id)?.items, list.items)
        XCTAssertEqual(record(list.id)?.bases[account]?.itemIds, list.items.map(\.id))
        XCTAssertNil(record(list.id)?.createSentTo, "the read's base clears the marker")
        XCTAssertEqual(server.calls.filter { if case .add = $0 { true } else { false } }, [])
    }

    func test_replayedCreate_doesNotUndoARenameMadeElsewhere() async throws {
        let list = try library.create(name: "Mine", drafts: [episode(1)])
        let later = list.namedAt.addingTimeInterval(3_600)
        server.script(.put, .landsLate, .before { $0.renameElsewhere(list.id, to: "Renamed on the web", at: later) })

        await pass()
        await pass()

        XCTAssertEqual(puts(server).first, puts(server).dropFirst().first, "the replay is the same create")
        XCTAssertEqual(server.lists[list.id]?.name, "Renamed on the web")
        XCTAssertEqual(record(list.id)?.name, "Renamed on the web", "the server's last-writer-wins verdict")
        XCTAssertEqual(record(list.id)?.bases[account]?.name, "Renamed on the web")
        XCTAssertEqual(record(list.id)?.items, list.items)
    }

    // MARK: - Deleted elsewhere

    func test_tombstone_dropsListAndPendingEdits() async throws {
        let list = try syncedList("Old", items: [1])
        try library.add(episode(2), to: list.id)
        try library.rename(list.id, to: "Renamed")
        server.tombstone(list.id)
        XCTAssertNotNil(record(list.id))

        await pass()

        XCTAssertNil(record(list.id))
        XCTAssertEqual(server.calls, [.fetchLists], "nothing is sent for a list the server tombstoned")
    }

    func test_410OnAdd_dropsList() async throws {
        let list = try syncedList("Old", items: [1])
        try library.add(episode(2), to: list.id)
        server.script(.add, .before { $0.tombstone(list.id) })

        await pass()

        XCTAssertEqual(server.count(.add), 1)
        XCTAssertNil(record(list.id), "a 410 drops the list and its edits")

        await pass()
        XCTAssertEqual(server.count(.add), 1, "nothing is retried")
        XCTAssertEqual(server.count(.fetchList), 0, "and the list is not pulled back")
    }

    func test_bare404_isAFailure_listStays() async throws {
        let list = try syncedList("Old", items: [1])
        try library.add(episode(2), to: list.id)
        server.script(.add, .fail(.failed))

        await pass()

        let kept = try XCTUnwrap(record(list.id), "a 404 with no known word is a failure, not a delete")
        XCTAssertEqual(kept.items.count, 2)
        XCTAssertEqual(kept.bases[account]?.itemIds, [list.items[0].id], "the add is still pending")
        XCTAssertEqual(server.count(.add), 1)

        await pass()
        XCTAssertEqual(server.count(.add), 2, "and is sent again at the next pass")
        XCTAssertEqual(record(list.id)?.bases[account]?.itemIds.count, 2)
    }

    func test_unlistedNeverSynced_isUploaded() async throws {
        // Synced with another account only: never synced with this one.
        let list = try syncedList("Elsewhere", items: [1, 2], account: "other-account", on: makeServer())

        await pass()

        XCTAssertEqual(puts(server), [.put(id: list.id, name: "Elsewhere", clientUpdatedAt: stamp(list.namedAt),
                                           itemIds: list.items.map(\.id))])
        XCTAssertNotNil(record(list.id))
        XCTAssertEqual(record(list.id)?.bases[account]?.itemIds, list.items.map(\.id))
        XCTAssertEqual(record(list.id)?.bases["other-account"], list.bases["other-account"])
    }

    func test_unlistedSyncedBefore_isDeletedElsewhere() async throws {
        let list = try syncedList("Gone", items: [1], onServer: false)
        XCTAssertNotNil(record(list.id))

        await pass()

        XCTAssertNil(record(list.id), "synced with this account before, now neither listed nor tombstoned")
        XCTAssertEqual(server.calls, [.fetchLists], "and not uploaded again")
    }

    func test_listSyncedDuringThisPass_isNotJudgedMissing() async throws {
        let list = try library.create(name: "New", drafts: [episode(1)])
        let other = serverItem(9)
        let reached = suspension(of: server)
        server.script(.put, .suspend)
        // Another device writes right before the add lands, so the add's answer skips a version and the list is read
        // again in this pass. This pass's index, read before the create, does not list it.
        server.script(.add, .before { $0.addElsewhere(other, to: list.id) })

        let running = Task { await self.pass() }
        await fulfillment(of: [reached], timeout: 5)
        try library.add(episode(2), to: list.id)
        let added = try XCTUnwrap(record(list.id)?.items.last?.id)
        server.resume()
        await running.value

        let kept = try XCTUnwrap(record(list.id), "a list synced during this pass is not judged by this pass's index")
        XCTAssertTrue(server.calls.contains(.fetchList(list.id)), "the skipped version is read again in this pass")
        XCTAssertEqual(kept.items.map(\.id), [list.items[0].id, other.id, added])
        XCTAssertEqual(kept.items.map(\.id), server.lists[list.id]?.items.map(\.id))
        XCTAssertFalse(kept.needsReread)
        XCTAssertEqual(kept.bases[account]?.version, server.lists[list.id]?.version)
    }

    func test_serverTombstoneOfALocalTombstone_keepsTheOtherAccountsDelete() async throws {
        var list = try syncedList("Both", items: [1])
        list.bases["other-account"] = SavedListBase(version: 1, name: "Both", itemIds: list.items.map(\.id),
                                                    appliedAt: longAgo)
        library.apply(list)
        library.delete(list.id)
        server.tombstone(list.id)

        await pass()

        let tombstone = try XCTUnwrap(record(list.id), "the other account still owes its DELETE")
        XCTAssertTrue(tombstone.deletedLocally)
        XCTAssertEqual(Array(tombstone.bases.keys), ["other-account"])
        XCTAssertEqual(server.count(.delete), 0, "this account already holds the tombstone")
    }

    // MARK: - Account switch

    func test_accountSwitch_uploadsListsAndDeletesNone() async throws {
        let first = makeServer()
        let a = try syncedList("A", items: [1], account: "first-account", on: first)
        let b = try syncedList("B", items: [2], account: "first-account", on: first)

        await pass()   // the new account lists nothing

        XCTAssertNotNil(record(a.id))
        XCTAssertNotNil(record(b.id))
        XCTAssertEqual(puts(server).count, 2, "the device's lists are uploaded to the new account")
        XCTAssertEqual(server.lists[a.id]?.items, a.items)
        XCTAssertEqual(server.lists[b.id]?.items, b.items)
        XCTAssertEqual(record(a.id)?.bases[account]?.itemIds, a.items.map(\.id))
        XCTAssertEqual(record(a.id)?.bases["first-account"], a.bases["first-account"], "the other account's base stays")
        XCTAssertEqual(record(b.id)?.bases["first-account"], b.bases["first-account"])
        XCTAssertTrue(first.calls.isEmpty)
    }

    func test_answerAfterAccountSwitch_isDropped() async throws {
        let list = try library.create(name: "Mine", drafts: [episode(1)])
        let second = try library.create(name: "Also mine", drafts: [episode(2)])
        let reached = suspension(of: server)
        server.script(.put, .suspend)

        let running = Task { await self.pass() }
        await fulfillment(of: [reached], timeout: 5)
        accountIsCurrent = false   // the listener switched account while the create was out
        server.resume()
        await running.value

        XCTAssertNotNil(server.lists[list.id], "the old account's server took the create")
        var sentOnly = list
        sentOnly.createSentTo = [account]   // marked before the PUT went out, and kept on an account switch
        XCTAssertEqual(record(list.id), sentOnly, "but nothing from its answer is applied")
        XCTAssertEqual(record(second.id), second)
        XCTAssertEqual(puts(server).count, 1, "and nothing more is sent")
    }

    // MARK: - Account identity

    /// A YourPods profile on `server` (nil: a local one) for `email`.
    private func proProfile(_ server: String?, email: String = "Listener@Example.com") -> ServerProfile {
        ServerProfile(name: "YourPods", baseUrl: server, username: email, deviceId: "test-device", profileType: .yourpodsPro)
    }

    /// The key is the server's host, lowercased, then the Firebase UID as it is (a UID is case-sensitive). It is nil without a
    /// YourPods server profile whose URL has a host, or without a signed-in UID. `api.`, `share.` and `sync.yourpods.app`
    /// are one server (one container and one database), so all three
    /// are keyed `sync.yourpods.app`; every other host is its own.
    func test_accountKey_table() {
        let gpodder = ServerProfile(name: "Nextcloud", baseUrl: "https://cloud.example.com", username: "listener",
                                    deviceId: "test-device", profileType: .gpodder)
        let rows: [(why: String, profile: ServerProfile?, uid: String?, expected: String?)] = [
            ("a YourPods profile, signed in", proProfile("https://api.yourpods.app"), "uid-A", "sync.yourpods.app/uid-A"),
            ("only the host is lowercased", proProfile("https://API.YourPods.app/"), "UiD-A", "sync.yourpods.app/UiD-A"),
            ("the share host is the same server", proProfile("https://share.yourpods.app"), "uid-A", "sync.yourpods.app/uid-A"),
            ("the share host in any case", proProfile("https://SHARE.YourPods.APP"), "uid-A", "sync.yourpods.app/uid-A"),
            ("the sync host keys as itself", proProfile("https://sync.yourpods.app"), "uid-A", "sync.yourpods.app/uid-A"),
            ("the sync host in any case", proProfile("https://Sync.YourPods.app/v1"), "uid-A", "sync.yourpods.app/uid-A"),
            ("a path is not part of the host", proProfile("https://staging.yourpods.app/v1"), "uid-A", "staging.yourpods.app/uid-A"),
            ("another host is its own", proProfile("https://pods.example.org"), "uid-A", "pods.example.org/uid-A"),
            ("no profile", nil, "uid-A", nil),
            ("a local profile has no server", proProfile(nil), "uid-A", nil),
            ("a gPodder profile takes no list routes", gpodder, "uid-A", nil),
            ("no Firebase user is signed in", proProfile("https://api.yourpods.app"), nil, nil),
            ("an empty UID", proProfile("https://api.yourpods.app"), "", nil),
            ("a server URL with no host", proProfile("not a url"), "uid-A", nil),
            ("an empty server URL", proProfile(""), "uid-A", nil),
        ]
        for row in rows {
            XCTAssertEqual(SavedListAccountKey.current(profile: row.profile, firebaseUID: row.uid), row.expected, row.why)
        }
    }

    /// An account deleted on another device and made again with the same email starts with an empty index:
    /// the deletion took its lists and their tombstones. Keyed by email, both lives of the account were one key, and every
    /// list this device synced with the old one read as deleted elsewhere and was purged. The account made again has a new
    /// Firebase UID, so a new key: its first pass uploads the lists and purges none.
    func test_recreatedAccount_newFirebaseUID_uploadsInsteadOfPurging() async throws {
        let profile = proProfile("https://api.yourpods.app")
        let before = try XCTUnwrap(SavedListAccountKey.current(profile: profile, firebaseUID: "uid-before"))
        let after = try XCTUnwrap(SavedListAccountKey.current(profile: profile, firebaseUID: "uid-made-again"))
        XCTAssertNotEqual(before, after, "the account made again is another account")
        let a = try syncedList("A", items: [1], account: before, onServer: false)
        let b = try syncedList("B", items: [2], account: before, onServer: false)

        let recreated = makeServer()
        await pass(recreated, account: after)

        XCTAssertNotNil(record(a.id), "not purged as deleted elsewhere")
        XCTAssertNotNil(record(b.id), "not purged as deleted elsewhere")
        XCTAssertEqual(puts(recreated).count, 2, "both are uploaded to the account made again")
        XCTAssertEqual(recreated.lists[a.id]?.items, a.items)
        XCTAssertEqual(recreated.lists[b.id]?.items, b.items)
        XCTAssertEqual(record(a.id)?.bases[after]?.itemIds, a.items.map(\.id))
    }

    /// Two YourPods profiles with one email on two servers (staging and production, a developer and a tester)
    /// are two accounts, even when one Firebase project signs both in as one UID. Keyed by email, each purged the other's lists on
    /// every switch. Now the other server's pass uploads the list, and the first server's base stays.
    func test_sameEmailOtherServer_isAnotherAccount() async throws {
        let production = try XCTUnwrap(SavedListAccountKey.current(profile: proProfile("https://api.yourpods.app"),
                                                                   firebaseUID: "uid-A"))
        let staging = try XCTUnwrap(SavedListAccountKey.current(profile: proProfile("https://staging.yourpods.app"),
                                                                firebaseUID: "uid-A"))
        XCTAssertNotEqual(production, staging, "the same email and UID on another server is another account")
        let list = try syncedList("Mine", items: [1, 2], account: production, onServer: false)

        let stagingServer = makeServer()
        await pass(stagingServer, account: staging)

        XCTAssertNotNil(record(list.id), "a list the other server holds is not deleted elsewhere here")
        XCTAssertEqual(stagingServer.lists[list.id]?.items, list.items, "it is uploaded to this server")
        XCTAssertEqual(record(list.id)?.bases[production], list.bases[production], "and the first server's base stays")
        XCTAssertNotNil(record(list.id)?.bases[staging])
    }

    // MARK: - Caps on upload

    func test_listLimit_keepsListLocal_andStopsCreatesThisPass() async throws {
        server.maxLists = 0   // the account already holds its cap of live lists
        let one = try library.create(name: "One", drafts: [episode(1)])
        let two = try library.create(name: "Two", drafts: [episode(2)])

        await pass()

        XCTAssertEqual(puts(server).count, 1, "no more creates after the first list_limit")
        XCTAssertEqual(record(one.id)?.uploadBlocked, true)
        XCTAssertEqual(record(two.id)?.uploadBlocked, true)
        XCTAssertNil(record(one.id)?.bases[account])
        XCTAssertEqual(library.lists.count, 2, "both stay on the device")

        server.maxLists = SavedListRules.maxLists
        await pass()
        XCTAssertEqual(puts(server).count, 3)
        XCTAssertEqual(record(one.id)?.uploadBlocked, false, "a pass under the cap clears it")
        XCTAssertEqual(record(two.id)?.uploadBlocked, false)
        XCTAssertEqual(record(two.id)?.bases[account]?.itemIds, two.items.map(\.id))
    }

    /// A `400` with a word is definite, so the list waits for a local change; one with no word may be
    /// a proxy's, so it is kept and sent again like `.failed`.
    func test_invalidCreate_aDefiniteWordWaitsForALocalChange_anUnreadableOneIsRetried() async throws {
        let rows: [(error: SavedListWireError, waits: Bool)] = [
            (.invalid(word: "invalid_item", index: 0, itemId: nil), true),
            (.invalid(word: "", index: nil, itemId: nil), false),
        ]
        for row in rows {
            let target = makeServer()
            let list = try library.create(name: "Refused", drafts: [episode(1)])
            target.script(.put, .fail(row.error))

            await pass(target)
            await pass(target)

            XCTAssertEqual(puts(target, of: list.id), row.waits ? 1 : 2, "\(row.error)")
            XCTAssertNotNil(record(list.id), "a refused create keeps the list on the device")
            guard row.waits else { continue }
            try library.rename(list.id, to: "Changed here")
            await pass(target)
            XCTAssertEqual(puts(target, of: list.id), 2, "a local change sends it again")
            XCTAssertNotNil(record(list.id)?.bases[account])
        }
    }

    func test_oversizedCreate_isSplitIntoCreatePlusAdds() async throws {
        let long = String(repeating: "x", count: 350_000)
        let list = try library.create(name: "Big", drafts: [episode(1, title: long), episode(2, title: long),
                                                            episode(3, title: long)])

        await pass()

        XCTAssertEqual(server.calls, [
            .fetchLists,
            .put(id: list.id, name: "Big", clientUpdatedAt: stamp(list.namedAt),
                 itemIds: Array(list.items.prefix(2).map(\.id))),
            .add(listId: list.id, itemId: list.items[2].id),
        ], "the create carries what fits under 900,000 bytes, and the rest follow as adds")
        XCTAssertEqual(server.lists[list.id]?.items.map(\.id), list.items.map(\.id))
        XCTAssertEqual(record(list.id)?.bases[account]?.itemIds, list.items.map(\.id))
        XCTAssertEqual(record(list.id)?.bases[account]?.version, 2)
    }

    // MARK: - Item answers

    func test_put201_refusedItemsBecomeLocalOnly_andAreNeverResent() async throws {
        let unresolvable = moment(1, of: 1)
        let resolvable = moment(2, of: 1)
        let resolvableClip = try XCTUnwrap(resolvable.clip)
        server.clips[resolvableClip.id] = resolvableClip
        let list = try library.create(name: "Clips", drafts: [episode(1), unresolvable, resolvable])

        await pass()

        let local = try XCTUnwrap(record(list.id))
        XCTAssertEqual(local.items.map(\.id), list.items.map(\.id), "a refused row stays as a local-only row")
        XCTAssertEqual(local.items.map(\.refused), [false, true, false])
        XCTAssertEqual(local.bases[account]?.itemIds, [list.items[0].id, list.items[2].id])
        XCTAssertEqual(server.lists[list.id]?.items.map(\.id), [list.items[0].id, list.items[2].id])

        await pass()
        XCTAssertEqual(puts(server).count, 1)
        XCTAssertEqual(server.count(.add), 0, "a refused row is never sent again")
        XCTAssertEqual(server.count(.remove), 0)
    }

    func test_put201_mergedIdsAreReplaced() async throws {
        var list = try library.create(name: "Twice", drafts: [episode(1), episode(2)])
        var duplicate = list.items[0]
        duplicate.id = SavedListRules.newId()
        list.items.append(duplicate)
        library.apply(list)

        await pass()

        let kept = [list.items[0].id, list.items[1].id]
        XCTAssertEqual(puts(server).first, .put(id: list.id, name: "Twice", clientUpdatedAt: stamp(list.namedAt),
                                                itemIds: list.items.map(\.id)))
        XCTAssertEqual(record(list.id)?.items.map(\.id), kept, "the merged element is the item already there")
        XCTAssertEqual(record(list.id)?.bases[account]?.itemIds, kept)

        await pass()
        XCTAssertEqual(server.count(.add), 0)
        XCTAssertEqual(server.count(.remove), 0)
        XCTAssertEqual(server.count(.order), 0)
    }

    func test_addExisted_adoptsStoredId() async throws {
        let list = try syncedList("Mine", items: [1])
        let stored = serverItem(2)
        // The server holds episode 2 under its own id, at the version the device's base names.
        server.seed(id: list.id, name: "Mine", version: 1, items: list.items + [stored])
        try library.add(episode(2), to: list.id)

        await pass()

        XCTAssertEqual(server.count(.add), 1)
        XCTAssertEqual(record(list.id)?.items.map(\.id), [list.items[0].id, stored.id],
                       "the stored id replaces the device's")
        XCTAssertEqual(record(list.id)?.bases[account]?.itemIds, [list.items[0].id, stored.id])
        XCTAssertEqual(record(list.id)?.bases[account]?.version, 1, "existed keeps the version")

        await pass()
        XCTAssertEqual(server.count(.add), 1, "nothing is left to add")
    }

    func test_listFullOnAdd_stopsAdds_andSendsNoOrderForRowsThatDidNotLand() async throws {
        let list = try syncedList("Mine", items: [1])
        server.maxItems = 1   // the server's copy is full
        try library.add(episode(2), to: list.id)
        try library.add(episode(3), to: list.id)
        library.move(in: list.id, fromOffsets: [2], toOffset: 0)   // the device: 3, 1, 2

        await pass()

        XCTAssertEqual(server.count(.add), 1, "no more adds after list_full")
        XCTAssertEqual(server.count(.order), 0, "the order differs only by rows the server doesn't hold")
        XCTAssertEqual(record(list.id)?.items.count, 3, "the rows stay on the device")
        XCTAssertEqual(record(list.id)?.bases[account]?.itemIds, [list.items[0].id])

        server.maxItems = SavedListRules.maxItems
        await pass()
        XCTAssertEqual(record(list.id)?.items.map(\.id), server.lists[list.id]?.items.map(\.id),
                       "sent once there is room")
    }

    func test_addClipNotFound_marksRefused() async throws {
        let list = try syncedList("Mine", items: [1])
        try library.add(moment(1, of: 1), to: list.id)   // a clip this account cannot resolve

        await pass()

        XCTAssertEqual(server.count(.add), 1)
        XCTAssertEqual(record(list.id)?.items.map(\.refused), [false, true], "kept as a local-only row")
        XCTAssertEqual(record(list.id)?.bases[account]?.itemIds, [list.items[0].id])

        await pass()
        XCTAssertEqual(server.count(.add), 1, "and never sent again")
    }

    // MARK: - Order and versions

    func test_orderConflict_takesServerOrder() async throws {
        let list = try syncedList("Mine", items: [1, 2, 3])
        let ids = list.items.map(\.id)
        library.move(in: list.id, fromOffsets: [2], toOffset: 0)   // the device: 3, 1, 2
        // The web reorders to 2, 3, 1 right before the device's reorder lands.
        server.script(.order, .before { $0.reorderElsewhere(list.id, to: [ids[1], ids[2], ids[0]]) })

        await pass()

        XCTAssertEqual(server.count(.order), 1)
        XCTAssertEqual(record(list.id)?.items.map(\.id), [ids[1], ids[2], ids[0]], "the server's order is taken")
        XCTAssertEqual(record(list.id)?.bases[account]?.version, 2)
        XCTAssertEqual(record(list.id)?.bases[account]?.itemIds, [ids[1], ids[2], ids[0]])

        await pass()
        XCTAssertEqual(server.count(.order), 1, "nothing is left to push")
    }

    /// Web rule 1: an answer whose version is off the expected one is not taken as this device's view of the list.
    func test_versionSkip_rereadsInsteadOfApplying() async throws {
        let list = try syncedList("Mine", items: [1])
        try library.add(episode(2), to: list.id)
        let added = try XCTUnwrap(record(list.id)?.items.last?.id)
        let other = serverItem(3)
        server.script(.add, .before { $0.addElsewhere(other, to: list.id) })
        server.script(.fetchList, .fail(.failed))   // the re-read fails, so what the pass kept shows

        await pass()

        let kept = try XCTUnwrap(record(list.id))
        XCTAssertEqual(server.count(.fetchList), 1, "read again in the same pass")
        XCTAssertTrue(kept.needsReread)
        XCTAssertEqual(kept.bases[account]?.version, 1, "the skipped version is not adopted")
        XCTAssertEqual(kept.bases[account]?.itemIds, [list.items[0].id, added], "but the add that landed is recorded")
        XCTAssertEqual(kept.items.map(\.id), [list.items[0].id, added])

        await pass()

        XCTAssertEqual(record(list.id)?.items.map(\.id), [list.items[0].id, other.id, added])
        XCTAssertEqual(record(list.id)?.items.map(\.id), server.lists[list.id]?.items.map(\.id))
        XCTAssertEqual(record(list.id)?.bases[account]?.version, 3)
        XCTAssertEqual(record(list.id)?.needsReread, false)
        XCTAssertEqual(server.count(.add), 1, "the add is not sent twice")
    }

    /// A version skip still records the row that landed in the base. Without it, a later local
    /// remove of that row would merge as a server addition and the row would come back.
    func test_versionSkip_thenALocalRemove_isSent_andTheRowStaysGone() async throws {
        let list = try syncedList("Mine", items: [1])
        try library.add(episode(2), to: list.id)
        let added = try XCTUnwrap(record(list.id)?.items.last?.id)
        let other = serverItem(3)
        server.script(.add, .before { $0.addElsewhere(other, to: list.id) })
        server.script(.fetchList, .fail(.failed))
        await pass()

        library.remove(itemId: added, from: list.id)
        await pass()

        XCTAssertEqual(server.calls.last, .remove(listId: list.id, itemId: added))
        XCTAssertEqual(server.lists[list.id]?.items.map(\.id), [list.items[0].id, other.id])
        XCTAssertEqual(record(list.id)?.items.map(\.id), [list.items[0].id, other.id], "the removed row stays gone")
    }

    func test_localDelete_sendsDelete_thenPurges() async throws {
        let rows: [(answer: SavedListWireError?, purged: Bool)] = [(nil, true), (.gone, true), (.failed, false)]
        for row in rows {
            let target = makeServer()
            let list = try syncedList("Doomed", items: [1], on: target)
            library.delete(list.id)
            XCTAssertEqual(record(list.id)?.deletedLocally, true, "a synced list leaves a tombstone")
            if let answer = row.answer { target.script(.delete, .fail(answer)) }

            await pass(target)

            XCTAssertEqual(target.calls.filter { if case .delete = $0 { true } else { false } }, [.delete(list.id)])
            XCTAssertEqual(record(list.id) == nil, row.purged, "\(String(describing: row.answer))")
            XCTAssertEqual(target.count(.put), 0, "a tombstone is never uploaded")
        }
    }

    func test_deleteUnderAnotherProfile_isSentWhenTheAccountReturns_andTheListNeverComesBack() async throws {
        let home = makeServer()
        let list = try syncedList("Shared", items: [1], account: "home-account", on: home)
        library.delete(list.id)   // deleted while another profile was active

        let other = makeServer()
        await pass(other, account: "other-account")
        XCTAssertNotNil(record(list.id))
        XCTAssertEqual(other.calls, [.fetchLists], "a tombstone with no base for this account is never sent or pulled")

        await pass(home, account: "home-account")
        XCTAssertEqual(home.calls, [.fetchLists, .delete(list.id)])
        XCTAssertNil(record(list.id))

        await pass(home, account: "home-account")
        XCTAssertNil(record(list.id), "the list never comes back")
        XCTAssertTrue(library.lists.isEmpty)
        XCTAssertEqual(home.count(.fetchList), 0)
    }

    func test_listDeletedDuringItsCreate_isDeletedOnTheServerAtTheNextPass() async throws {
        let list = try library.create(name: "Short-lived", drafts: [episode(1)])
        let reached = suspension(of: server)
        server.script(.put, .suspend)

        let running = Task { await self.pass() }
        await fulfillment(of: [reached], timeout: 5)
        library.delete(list.id)
        XCTAssertEqual(record(list.id)?.deletedLocally, true, "the create may land, so a tombstone stays")
        server.resume()
        await running.value

        XCTAssertEqual(record(list.id)?.deletedLocally, true, "the server now holds it, so a DELETE is owed")
        XCTAssertNotNil(record(list.id)?.bases[account])
        XCTAssertNil(record(list.id)?.createSentTo)
        XCTAssertTrue(library.lists.isEmpty)

        await pass()
        XCTAssertEqual(server.count(.delete), 1)
        XCTAssertNil(record(list.id))
        XCTAssertNil(server.lists[list.id])
        XCTAssertTrue(library.lists.isEmpty, "and it is not pulled back")
    }

    /// A `200` to a create is read; a delete during that read is sent at the next pass, and the index
    /// never brings the list back.
    func test_listDeletedDuringTheReadAfterA200Create_isDeletedNextPass_andNeverPulledBack() async throws {
        let list = try library.create(name: "Mine", drafts: [episode(1)])
        server.script(.put, .landsLate)
        await pass()   // the create lands after the next index read, and its answer is lost

        let reached = suspension(of: server)
        server.script(.fetchList, .suspend)
        let running = Task { await self.pass() }   // the replay is answered 200, so the list is read
        await fulfillment(of: [reached], timeout: 5)
        library.delete(list.id)
        server.resume()
        await running.value
        XCTAssertTrue(library.lists.isEmpty)

        await pass()
        XCTAssertEqual(server.count(.delete), 1, "the DELETE goes out at the next pass")
        XCTAssertNil(server.lists[list.id])
        XCTAssertNil(record(list.id), "and the file is purged")

        await pass()
        XCTAssertTrue(library.allRecords().isEmpty, "the list is never pulled back")
    }

    /// A list this account's index names but this device never synced with it (another device uploaded it) is
    /// read; a delete during that read owes this account its DELETE too.
    func test_listDeletedDuringTheReadOfAListedListWithNoBase_isDeletedOnThisAccount() async throws {
        var list = try library.create(name: "Shared", drafts: [episode(1)])
        list.bases["other-account"] = SavedListBase(version: 1, name: "Shared", itemIds: list.items.map(\.id),
                                                    appliedAt: longAgo)
        library.apply(list)
        server.seed(id: list.id, name: "Shared", items: list.items)
        let reached = suspension(of: server)
        server.script(.fetchList, .suspend)

        let running = Task { await self.pass() }
        await fulfillment(of: [reached], timeout: 5)
        library.delete(list.id)   // a tombstone owed to the other account only
        server.resume()
        await running.value

        await pass()
        XCTAssertEqual(server.count(.delete), 1, "this account is sent its DELETE too")
        XCTAssertNil(server.lists[list.id])
        XCTAssertEqual(record(list.id)?.bases.keys.sorted(), ["other-account"], "the tombstone still waits for it")
        XCTAssertEqual(record(list.id)?.deletedLocally, true)
    }

    /// The server may hold a list whose create answer was never applied; a delete still reaches it.
    func test_deleteAfterALostCreateAnswer_sendsDelete_andTheListNeverComesBack() async throws {
        enum Loss { case answerLost, passCancelled }
        for loss in [Loss.answerLost, .passCancelled] {
            let target = makeServer()
            let list = try library.create(name: "Lost", drafts: [episode(1)])
            switch loss {
            case .answerLost:
                target.script(.put, .landsLate)
                await pass(target)
            case .passCancelled:
                let reached = suspension(of: target)
                target.script(.put, .suspend)
                let running = Task { await self.pass(target) }
                await fulfillment(of: [reached], timeout: 5)
                running.cancel()
                target.resume()
                await running.value
            }
            XCTAssertNil(record(list.id)?.bases[account], "\(loss): the answer was never applied")
            library.delete(list.id)

            await pass(target)
            await pass(target)

            XCTAssertEqual(target.count(.delete), 1, "\(loss)")
            XCTAssertNil(target.lists[list.id], "\(loss)")
            XCTAssertNil(record(list.id), "\(loss): purged")
            XCTAssertEqual(target.count(.fetchList), 0, "\(loss): never pulled back")
        }
    }

    /// A definite "not created" clears the marker, so a later delete purges at once; an answer that may hide a
    /// landed create keeps it, so the delete is sent.
    func test_definiteNotCreated_clearsTheMarker() async throws {
        let rows: [(error: SavedListWireError, markerKept: Bool)] = [
            (.listLimit, false),
            (.invalid(word: "invalid_item", index: 0, itemId: nil), false),
            (.failed, true),
            (.invalid(word: "", index: nil, itemId: nil), true),
        ]
        for row in rows {
            let target = makeServer()
            let list = try library.create(name: "Refused", drafts: [episode(1)])
            target.script(.put, .fail(row.error))

            await pass(target)
            XCTAssertEqual(record(list.id)?.createSentTo == [account], row.markerKept, "\(row.error)")

            library.delete(list.id)
            XCTAssertEqual(record(list.id) != nil, row.markerKept,
                           "\(row.error): a tombstone only if it may have landed")
            await pass(target)
            XCTAssertEqual(target.count(.delete), row.markerKept ? 1 : 0, "\(row.error)")
            XCTAssertNil(record(list.id), "\(row.error): gone either way")
        }
    }

    // MARK: - Edits during a pass

    func test_localEditDuringARead_isNotOverwritten() async throws {
        let list = try syncedList("Mine", items: [1])
        let other = serverItem(3)
        server.addElsewhere(other, to: list.id)   // the version moved, so the pass reads the list
        let reached = suspension(of: server)
        server.script(.fetchList, .suspend)

        let running = Task { await self.pass() }
        await fulfillment(of: [reached], timeout: 5)
        try library.add(episode(2), to: list.id)
        try library.rename(list.id, to: "Renamed here")
        let added = try XCTUnwrap(record(list.id)?.items.last?.id)
        server.resume()
        await running.value

        let expected = [list.items[0].id, other.id, added]
        XCTAssertEqual(record(list.id)?.name, "Renamed here")
        XCTAssertEqual(record(list.id)?.items.map(\.id), expected)
        XCTAssertEqual(server.lists[list.id]?.name, "Renamed here", "the edits are pushed in the same pass")
        XCTAssertEqual(server.lists[list.id]?.items.map(\.id), expected)
        XCTAssertEqual(record(list.id)?.bases[account]?.itemIds, expected)
    }

    func test_localEditDuringAPush_isNotOverwritten() async throws {
        let list = try syncedList("Mine", items: [1])
        try library.add(episode(2), to: list.id)
        let reached = suspension(of: server)
        server.script(.add, .suspend)

        let running = Task { await self.pass() }
        await fulfillment(of: [reached], timeout: 5)
        try library.add(episode(3), to: list.id)
        try library.rename(list.id, to: "Renamed during the push")
        library.move(in: list.id, fromOffsets: [2], toOffset: 0)
        let edited = try XCTUnwrap(record(list.id)?.items.map(\.id))
        server.resume()
        await running.value

        XCTAssertEqual(edited.count, 3)
        XCTAssertEqual(record(list.id)?.name, "Renamed during the push")
        XCTAssertEqual(record(list.id)?.items.map(\.id), edited)
        XCTAssertEqual(server.lists[list.id]?.name, "Renamed during the push")
        XCTAssertEqual(server.lists[list.id]?.items.map(\.id), edited)
        XCTAssertEqual(record(list.id)?.bases[account]?.itemIds, edited)
    }

    func test_offlineAddThenRemove_sendsNothing() async throws {
        let list = try syncedList("Mine", items: [1])
        try library.add(episode(2), to: list.id)
        let added = try XCTUnwrap(record(list.id)?.items.last?.id)
        library.remove(itemId: added, from: list.id)

        await pass()
        XCTAssertEqual(server.calls, [.fetchLists])

        try library.add(episode(2), to: list.id)
        await pass()
        XCTAssertEqual(server.count(.add), 1, "the same add, kept, is sent")
    }

    /// `locked` is outside `version`, so a list marked for re-read is read although its version is unchanged.
    func test_needsReread_refetchesEvenWhenVersionIsUnchanged() async throws {
        let list = try syncedList("Mine", items: [1])
        server.lock(list.items[0].id, in: list.id)

        await pass()
        XCTAssertEqual(server.count(.fetchList), 0, "an unchanged version and no mark: no read")

        library.markListsForReread(holding: [rowKey(list.items[0])])
        XCTAssertEqual(record(list.id)?.needsReread, true)
        await pass()

        XCTAssertEqual(server.count(.fetchList), 1)
        XCTAssertEqual(record(list.id)?.items.first?.locked, true)
        XCTAssertEqual(record(list.id)?.needsReread, false)
    }

    // MARK: - Running and gating

    func test_indexFailure_stopsThePass_andEveryEditStaysPending() async throws {
        let synced = try syncedList("Synced", items: [1])
        try library.add(episode(2), to: synced.id)
        let local = try library.create(name: "Local", drafts: [episode(3)])
        server.script(.fetchLists, .fail(.failed))

        await pass()
        XCTAssertEqual(server.calls, [.fetchLists], "nothing is sent after the index fails")
        XCTAssertNil(record(local.id)?.bases[account])

        await pass()
        XCTAssertEqual(server.count(.add), 1, "the edits went out at the next pass")
        XCTAssertEqual(server.count(.put), 1)
    }

    // MARK: - A systemic failure ends the pass

    /// A systemic failure (a 429, a 5xx, a locked account, a sign-in token that cannot be refreshed) would meet every further
    /// request of the pass, and a 429's bucket is the whole household's. So it ends the pass: nothing is sent for the second
    /// list, and both lists' edits stay pending for the next pass, which sends them.
    func test_systemicFailure_onTheFirstList_sendsNothingForTheSecond_andKeepsEdits() async throws {
        let first = try syncedList("First", items: [1])
        let second = try syncedList("Second", items: [2])
        try library.add(episode(3), to: first.id)
        try library.add(episode(4), to: second.id)
        let firstAdd = try XCTUnwrap(record(first.id)?.items.last?.id)
        server.script(.add, .fail(.systemic))

        await pass()

        XCTAssertEqual(server.calls, [.fetchLists, .add(listId: first.id, itemId: firstAdd)],
                       "nothing is sent after the systemic failure")
        XCTAssertEqual(record(first.id)?.items.count, 2, "the first list keeps its edit")
        XCTAssertEqual(record(first.id)?.bases[account]?.itemIds, first.items.map(\.id), "and it is still pending")
        XCTAssertEqual(record(second.id)?.items.count, 2, "the second list keeps its edit")
        XCTAssertEqual(record(second.id)?.bases[account]?.itemIds, second.items.map(\.id), "and it is still pending")

        await pass()
        XCTAssertEqual(server.count(.add), 3, "both adds go out at the next pass")
        XCTAssertEqual(record(first.id)?.bases[account]?.itemIds.count, 2)
        XCTAssertEqual(record(second.id)?.bases[account]?.itemIds.count, 2)
    }

    /// The same on every route a pass sends, not only a list's push. Each row holds two of what the route sends, and the first
    /// is answered `.systemic`: the second is never sent, and nothing is applied, dropped or purged for either.
    func test_systemicFailure_onAnyRoute_endsThePass() async throws {
        typealias Row = (name: String, route: FakeListServer.Route, arrange: () throws -> [String], check: ([String]) -> Void)
        let rows: [Row] = [
            ("a tombstone's DELETE", .delete, {
                let ids = try ["One", "Two"].map { try self.syncedList($0, items: [1]).id }
                ids.forEach { self.library.delete($0) }
                return ids
            }, { ids in
                XCTAssertEqual(ids.map { self.record($0)?.deletedLocally }, [true, true], "[DELETE] both tombstones are kept")
            }),
            ("a read of a list whose version moved", .fetchList, {
                let ids = try ["One", "Two"].map { try self.syncedList($0, items: [1]).id }
                ids.forEach { self.server.renameElsewhere($0, to: "Renamed elsewhere", at: .distantPast) }
                return ids
            }, { ids in
                XCTAssertEqual(ids.map { self.record($0)?.name }, ["One", "Two"], "[read] nothing is merged")
            }),
            ("a create", .put, {
                try ["One", "Two"].map { try self.library.create(name: $0, drafts: [self.episode(1)]).id }
            }, { ids in
                XCTAssertEqual(ids.map { self.record($0)?.bases.isEmpty }, [true, true], "[create] neither is synced")
                XCTAssertEqual(self.record(ids[0])?.createSentTo, [self.account],
                               "[create] the first keeps its marker: its answer was never heard")
                XCTAssertNil(self.record(ids[1])?.createSentTo, "[create] the second was never sent")
            }),
            ("a pull of a list the device lacks", .fetchList, {
                let ids = ["aaaaaaaa-0000-4000-8000-000000000001", "aaaaaaaa-0000-4000-8000-000000000002"]
                ids.forEach { self.server.seed(id: $0, name: "On the server", items: [self.serverItem(1)]) }
                return ids
            }, { ids in
                XCTAssertTrue(ids.allSatisfy { self.record($0) == nil }, "[pull] nothing is pulled")
            }),
        ]
        for (index, row) in rows.enumerated() {
            await library.flushPendingWrites()
            library = SavedListLibrary(store: SavedListFileStore(directory: directory.appendingPathComponent("row-\(index)")),
                                       now: { [unowned self] in self.nextDate() })
            await library.load()
            server = makeServer()
            engine = makeEngine()
            let ids = try row.arrange()
            server.script(row.route, .fail(.systemic))

            await pass()

            XCTAssertEqual(server.calls.first, .fetchLists, "[\(row.name)] the index was read")
            XCTAssertEqual(server.calls.count, 2, "[\(row.name)] one request after the index, then nothing: \(server.calls)")
            XCTAssertEqual(server.calls.last?.route, row.route, "[\(row.name)] the request that failed")
            row.check(ids)
        }
    }

    /// A library over the test's directory whose list files read as sealed (a data-protection error, as before first
    /// unlock) while `sealed` holds true. `reads` counts every attempt to read one.
    private func sealableLibrary() -> (library: SavedListLibrary, sealed: OSAllocatedUnfairLock<Bool>,
                                       reads: OSAllocatedUnfairLock<Int>) {
        let sealed = OSAllocatedUnfairLock(initialState: true)
        let reads = OSAllocatedUnfairLock(initialState: 0)
        let store = SavedListFileStore(directory: directory, readFile: { url in
            reads.withLock { $0 += 1 }
            if sealed.withLock({ $0 }) { throw CocoaError(.fileReadNoPermission) }
            return try Data(contentsOf: url)
        })
        return (SavedListLibrary(store: store, now: { [unowned self] in self.nextDate() }), sealed, reads)
    }

    /// A pass over an unloaded library first tries to read the lists again. While they are still sealed the library
    /// looks like no lists, so the pass is skipped: it never uploads or purges on an empty read.
    func test_unloadedLibrary_skipsThePass() async throws {
        _ = try library.create(name: "On disk", drafts: [episode(1)])
        await library.flushPendingWrites()
        server.seed(id: "aaaaaaaa-0000-4000-8000-000000000001", name: "On the server", items: [])
        let (unloaded, _, reads) = sealableLibrary()
        let unloadedEngine = SavedListSyncEngine(library: unloaded, now: { [unowned self] in self.nextDate() },
                                                 debounce: .zero)
        await unloaded.load()
        XCTAssertFalse(unloaded.isLoaded, "precondition: the files are sealed")
        let readsBefore = reads.withLock { $0 }

        await unloadedEngine.sync(using: server, account: account, isCurrent: { true })

        XCTAssertGreaterThan(reads.withLock { $0 }, readsBefore, "the pass first tried to read the lists again")
        XCTAssertFalse(unloaded.isLoaded, "still sealed")
        XCTAssertTrue(server.calls.isEmpty, "an unloaded library looks like no lists, so the pass is skipped")
        XCTAssertTrue(unloaded.allRecords().isEmpty)
    }

    /// A launch before first unlock leaves the library unloaded. Once the files are readable, the next pass reads them
    /// and runs, with no other call to `load()`. The app also reads them again when it comes to the foreground.
    func test_unloadedLibrary_isLoadedBeforeThePass_whenTheDirectoryBecomesReadable() async throws {
        let list = try library.create(name: "On disk", drafts: [episode(1)])
        await library.flushPendingWrites()
        server.seed(id: "aaaaaaaa-0000-4000-8000-000000000001", name: "On the server", items: [])
        let (unloaded, sealed, _) = sealableLibrary()
        let unloadedEngine = SavedListSyncEngine(library: unloaded, now: { [unowned self] in self.nextDate() },
                                                 debounce: .zero)
        await unloaded.load()
        XCTAssertFalse(unloaded.isLoaded, "precondition: a launch before first unlock left it unloaded")

        sealed.withLock { $0 = false }   // the device is unlocked
        await unloadedEngine.sync(using: server, account: account, isCurrent: { true })

        XCTAssertTrue(unloaded.isLoaded, "the pass read the lists first")
        XCTAssertEqual(server.count(.fetchLists), 1, "then it ran")
        XCTAssertEqual(unloaded.allRecords().count, 2, "the list on disk, and the one pulled from the server")
        XCTAssertEqual(server.lists[list.id]?.items, list.items, "the list on disk was uploaded")
        await unloaded.flushPendingWrites()

        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        let app = try String(contentsOf: root.appendingPathComponent("YourPods/YourPods/YourPodsApp.swift"), encoding: .utf8)
        let phase = try XCTUnwrap(app.range(of: ".onChange(of: scenePhase, initial: false)")?.lowerBound)
        let active = try XCTUnwrap(app.range(of: "if newPhase == .active {", range: phase..<app.endIndex)?.lowerBound)
        let background = try XCTUnwrap(app.range(of: "if newPhase == .background {", range: active..<app.endIndex)?.lowerBound)
        let activeBranch = String(app[active..<background])
        XCTAssertTrue(activeBranch.contains("if let savedLists = playerManager.savedListEngine?.library, !savedLists.isLoaded {"),
                      "the .active branch reads an unloaded library again")
        XCTAssertEqual(activeBranch.components(separatedBy: "await savedLists.load()").count - 1, 1, "with one call")
    }

    /// An `/auth/session` answer that arrives while the library is unloaded (a launch before first unlock)
    /// marks nothing, because no list is held yet. It is not recorded either, so the same answer after the lists are read is
    /// still a change: it marks the clip lists, and the process's one re-read is not lost.
    func test_ultraAnswerWhileUnloaded_isNotRecorded_soTheSameAnswerLaterMarksTheClipLists() async throws {
        let list = try library.create(name: "Moments", drafts: [moment(1, of: 1)])
        await library.flushPendingWrites()
        let (unloaded, sealed, _) = sealableLibrary()
        let unloadedEngine = SavedListSyncEngine(library: unloaded, now: { [unowned self] in self.nextDate() },
                                                 debounce: .zero)
        await unloaded.load()
        XCTAssertFalse(unloaded.isLoaded, "precondition: a launch before first unlock left it unloaded")

        unloadedEngine.ultraAdvisoryChanged(isUltra: true, account: account)
        XCTAssertTrue(unloaded.allRecords().isEmpty, "no list is held yet, so nothing is marked")

        sealed.withLock { $0 = false }   // the device is unlocked
        await unloaded.load()
        XCTAssertEqual(unloaded.list(list.id)?.needsReread, false, "precondition: the list read from disk is not marked")

        unloadedEngine.ultraAdvisoryChanged(isUltra: true, account: account)

        XCTAssertEqual(unloaded.list(list.id)?.needsReread, true,
                       "the same answer, the first one seen with the lists held, marks the clip list")
        await unloadedEngine.waitUntilIdle()
        await unloaded.flushPendingWrites()
    }

    func test_cancelledPass_appliesNothingAfterCancellation() async throws {
        let list = try library.create(name: "Mine", drafts: [episode(1)])
        let second = try library.create(name: "Also mine", drafts: [episode(2)])
        let reached = suspension(of: server)
        server.script(.put, .suspend)

        let running = Task { await self.pass() }
        await fulfillment(of: [reached], timeout: 5)
        running.cancel()
        server.resume()
        await running.value

        XCTAssertNotNil(server.lists[list.id], "the server took the create")
        var sentOnly = list
        sentOnly.createSentTo = [account]   // marked before the PUT went out, and kept on cancellation
        XCTAssertEqual(record(list.id), sentOnly, "but its answer is not applied after cancellation")
        XCTAssertEqual(record(second.id), second)
        XCTAssertEqual(puts(server).count, 1, "and nothing more is sent")
    }

    func test_requestPassDuringPass_runsOnceMore() async throws {
        _ = try library.create(name: "Mine", drafts: [episode(1)])
        openGate()
        let reached = suspension(of: server)
        server.script(.fetchLists, .suspend)

        engine.requestPass()
        await fulfillment(of: [reached], timeout: 5)
        engine.requestPass()
        engine.requestPass()
        server.resume()
        await engine.waitUntilIdle()

        XCTAssertEqual(server.count(.fetchLists), 2, "requests during a pass run it once more, not once each")
    }

    func test_requestPass_coalescesRequestsIntoOnePass() async throws {
        _ = try library.create(name: "Mine", drafts: [episode(1)])
        openGate()

        engine.requestPass()
        engine.requestPass()
        engine.requestPass()
        await engine.waitUntilIdle()

        XCTAssertEqual(server.count(.fetchLists), 1, "requests inside the debounce make one pass")
        XCTAssertEqual(server.count(.put), 1)
    }

    func test_gateNil_requestPassSendsNothing() async throws {
        let list = try library.create(name: "Mine", drafts: [episode(1)])
        let shut: [(@MainActor () -> SavedListSyncEngine.Binding?)?] = [nil, { nil }]
        for gate in shut {
            engine.gate = gate
            engine.requestPass()
            await engine.passNowIfAllowed(timeout: .seconds(1))
            await engine.waitUntilIdle()
            XCTAssertTrue(server.calls.isEmpty, "a missing or shut gate sends nothing")
        }

        openGate()
        engine.requestPass()
        await engine.waitUntilIdle()
        XCTAssertEqual(server.count(.put), 1, "an open gate sends the pass")
        XCTAssertNotNil(record(list.id)?.bases[account])
    }

    func test_passNowIfAllowed_runsAPass_andReturnsWhenItEnds() async throws {
        let list = try library.create(name: "Mine", drafts: [episode(1)])
        openGate()

        await engine.passNowIfAllowed(timeout: .seconds(60))

        XCTAssertEqual(server.count(.put), 1)
        XCTAssertNotNil(record(list.id)?.bases[account], "the pass ended before the call returned")
    }

    func test_passNowIfAllowed_returnsAtTheTimeout_whileThePassRuns() async throws {
        engine = makeEngine(sleep: { _ in })   // every wait ends at once, so the timeout is already up
        openGate()
        let list = try library.create(name: "Mine", drafts: [episode(1)])
        let reached = suspension(of: server)
        server.script(.put, .suspend)

        await engine.passNowIfAllowed(timeout: .seconds(3))
        XCTAssertNil(record(list.id)?.bases[account], "returned while the pass was still out")

        await fulfillment(of: [reached], timeout: 5)
        server.resume()
        await engine.waitUntilIdle()
        XCTAssertNotNil(record(list.id)?.bases[account], "the pass went on after the caller stopped waiting")
    }
}

// MARK: - The fake server

/// One account's lists on a fake server that keeps real state: versions that move only
/// on a write that changes what a reader sees, tombstones that answer `.gone` on every route but `DELETE`, the list
/// and item caps, `existed` by id or by row key, a replayed create that stores nothing, and clips it can or cannot
/// resolve. A test scripts one step per call of a route, and reads back every call made.
@MainActor
final class FakeListServer: SavedListSyncCapable {
    enum Route: Hashable {
        case fetchLists, fetchList, put, delete, add, remove, order
    }

    enum Call: Equatable {
        case fetchLists
        case fetchList(String)
        case put(id: String, name: String, clientUpdatedAt: String, itemIds: [String]?)
        case delete(String)
        case add(listId: String, itemId: String)
        case remove(listId: String, itemId: String)
        case order(listId: String, itemIds: [String], baseVersion: Int)

        var route: Route {
            switch self {
            case .fetchLists: .fetchLists
            case .fetchList: .fetchList
            case .put: .put
            case .delete: .delete
            case .add: .add
            case .remove: .remove
            case .order: .order
            }
        }
    }

    /// What the next call of a route does besides its ordinary work.
    enum Step {
        /// Answers with this error and changes nothing.
        case fail(SavedListWireError)
        /// Waits until the test calls `resume()`, then does its work.
        case suspend
        /// Another device writes first, then the call does its work.
        case before(@MainActor (FakeListServer) -> Void)
        /// The write lands only after the next index is read, and its answer is lost (`.failed`).
        case landsLate
    }

    struct Stored {
        var name: String
        var namedAt: Date
        var version: Int
        var items: [SavedListItem]
        var updatedAt: String
    }

    private(set) var lists: [String: Stored] = [:]
    private(set) var tombstones: [String] = []
    private(set) var calls: [Call] = []
    var maxLists = SavedListRules.maxLists
    var maxItems = SavedListRules.maxItems
    /// The clips this account can resolve, by lowercase id. Any other clip is refused on a create and `clip not found`
    /// on an add.
    var clips: [String: SavedListClip] = [:]
    /// Called when a call reaches a `.suspend` step.
    var onSuspend: (() -> Void)?

    private var creationOrder: [String] = []
    private var script: [Route: [Step]] = [:]
    private var suspended: [CheckedContinuation<Void, Never>] = []
    private var landAfterNextIndex: [() -> Void] = []

    func script(_ route: Route, _ steps: Step...) {
        script[route, default: []] += steps
    }

    func resume() {
        let waiting = suspended
        suspended = []
        waiting.forEach { $0.resume() }
    }

    func count(_ route: Route) -> Int {
        calls.filter { $0.route == route }.count
    }

    // MARK: Seeding, and other devices' writes

    func seed(id: String, name: String, version: Int = 1, items: [SavedListItem],
              updatedAt: String = "2026-11-17T18:07:26.915004Z") {
        if lists[id] == nil { creationOrder.append(id) }
        lists[id] = Stored(name: name, namedAt: .distantPast, version: version, items: items, updatedAt: updatedAt)
    }

    func tombstone(_ id: String) {
        lists[id] = nil
        creationOrder.removeAll { $0 == id }
        tombstones.append(id)
    }

    func renameElsewhere(_ id: String, to name: String, at date: Date) {
        lists[id]?.name = name
        lists[id]?.namedAt = date
        lists[id]?.version += 1
    }

    func addElsewhere(_ item: SavedListItem, to id: String) {
        lists[id]?.items.append(item)
        lists[id]?.version += 1
    }

    func reorderElsewhere(_ id: String, to itemIds: [String]) {
        guard let stored = lists[id] else { return }
        lists[id]?.items = itemIds.compactMap { itemId in stored.items.first { $0.id == itemId } }
        lists[id]?.version += 1
    }

    /// The account's reach to the item ended: `locked` turns true with no write, so `version` does not move.
    func lock(_ itemId: String, in id: String) {
        guard let index = lists[id]?.items.firstIndex(where: { $0.id == itemId }) else { return }
        lists[id]?.items[index].locked = true
    }

    // MARK: SavedListSyncCapable

    func fetchLists() async throws(SavedListWireError) -> ServerListIndex {
        calls.append(.fetchLists)
        _ = try await take(.fetchLists)
        let index = ServerListIndex(
            lists: creationOrder.compactMap { id in
                lists[id].map { ServerListSummary(id: id, name: $0.name, version: $0.version, itemCount: $0.items.count,
                                                  updatedAt: $0.updatedAt) }
            },
            deleted: tombstones.map { ServerListIndex.Tombstone(id: $0, deletedAt: "2026-11-17T18:10:00Z") },
            timestamp: "2026-11-17T18:10:00Z")
        let late = landAfterNextIndex
        landAfterNextIndex = []
        late.forEach { $0() }
        return index
    }

    func fetchList(id: String) async throws(SavedListWireError) -> ServerList {
        calls.append(.fetchList(id))
        _ = try await take(.fetchList)
        let stored = try live(id)
        return ServerList(id: id, name: stored.name, version: stored.version, updatedAt: stored.updatedAt,
                          items: stored.items)
    }

    func putList(id: String, name: String, clientUpdatedAt: String,
                 items: [ServerListItemInput]?) async throws(SavedListWireError) -> ServerListPutAnswer {
        calls.append(.put(id: id, name: name, clientUpdatedAt: clientUpdatedAt, itemIds: items?.map(\.id)))
        if try await take(.put) {
            landAfterNextIndex.append { [weak self] in
                _ = try? self?.put(id: id, name: name, stamp: clientUpdatedAt, items: items)
            }
            throw .failed
        }
        return try put(id: id, name: name, stamp: clientUpdatedAt, items: items)
    }

    func deleteList(id: String) async throws(SavedListWireError) {
        calls.append(.delete(id))
        _ = try await take(.delete)
        if lists[id] != nil { tombstone(id) }
    }

    func addListItem(listId: String,
                     item input: ServerListItemInput) async throws(SavedListWireError) -> ServerListAddAnswer {
        calls.append(.add(listId: listId, itemId: input.id))
        _ = try await take(.add)
        var stored = try live(listId)
        let key = SavedListRules.rowKey(episodeUrl: input.episodeUrl, clipId: input.clip?.id)
        if let held = stored.items.first(where: { $0.id == input.id.lowercased() })
            ?? stored.items.first(where: { Self.rowKey($0) == key }) {
            return ServerListAddAnswer(version: stored.version, existed: true, item: held)
        }
        guard let item = item(from: input) else { throw .clipNotFound }
        guard stored.items.count < maxItems else { throw .listFull }
        stored.items.append(item)
        stored.version += 1
        lists[listId] = stored
        return ServerListAddAnswer(version: stored.version, existed: false, item: item)
    }

    func removeListItem(listId: String, itemId: String) async throws(SavedListWireError) -> Int {
        calls.append(.remove(listId: listId, itemId: itemId))
        _ = try await take(.remove)
        var stored = try live(listId)
        guard stored.items.contains(where: { $0.id == itemId }) else { return stored.version }
        stored.items.removeAll { $0.id == itemId }
        stored.version += 1
        lists[listId] = stored
        return stored.version
    }

    func orderList(listId: String, itemIds: [String], baseVersion: Int) async throws(SavedListWireError) -> Int {
        calls.append(.order(listId: listId, itemIds: itemIds, baseVersion: baseVersion))
        _ = try await take(.order)
        var stored = try live(listId)
        guard baseVersion == stored.version else {
            throw .versionConflict(ServerList(id: listId, name: stored.name, version: stored.version,
                                              updatedAt: stored.updatedAt, items: stored.items))
        }
        var named = Set<String>()
        let front = itemIds.compactMap { id in stored.items.first { $0.id == id } }
            .filter { named.insert($0.id).inserted }
        let reordered = front + stored.items.filter { !named.contains($0.id) }
        guard reordered != stored.items else { return stored.version }
        stored.items = reordered
        stored.version += 1
        lists[listId] = stored
        return stored.version
    }

    // MARK: Internals

    /// Runs the route's next scripted step. True when the call's answer is lost and its write lands late.
    private func take(_ route: Route) async throws(SavedListWireError) -> Bool {
        guard let step = script[route]?.first else { return false }
        script[route]?.removeFirst()
        switch step {
        case .fail(let error):
            throw error
        case .suspend:
            await withCheckedContinuation { continuation in
                suspended.append(continuation)
                onSuspend?()
            }
        case .before(let write):
            write(self)
        case .landsLate:
            return true
        }
        return false
    }

    /// The live list, or `.gone`: `410` for a tombstone and `404 list_not_found` for an id never seen read the same.
    private func live(_ id: String) throws(SavedListWireError) -> Stored {
        guard let stored = lists[id] else { throw .gone }
        return stored
    }

    private func put(id: String, name: String, stamp: String,
                     items: [ServerListItemInput]?) throws(SavedListWireError) -> ServerListPutAnswer {
        guard !tombstones.contains(id) else { throw .gone }
        let stampedAt = EpisodeAction.isoWithTZFractional.date(from: stamp) ?? .distantPast
        if var stored = lists[id] {
            // A rename or a replayed create: `items` is not stored, and the name is last-writer-wins.
            if stampedAt >= stored.namedAt {
                if name != stored.name { stored.version += 1 }
                stored.name = name
                stored.namedAt = stampedAt
                lists[id] = stored
            }
            return ServerListPutAnswer(created: false, version: stored.version, name: stored.name,
                                       itemCount: stored.items.count, refused: [], merged: [])
        }
        guard lists.count < maxLists else { throw .listLimit }
        var stored = Stored(name: name, namedAt: stampedAt, version: 1, items: [],
                            updatedAt: "2026-11-17T18:07:26.915004Z")
        var refused: [String] = []
        var merged: [ServerListPutAnswer.Merge] = []
        for input in items ?? [] {
            guard let item = item(from: input) else {
                refused.append(input.id)
                continue
            }
            guard !stored.items.contains(where: { $0.id == item.id }) else { continue }
            if let held = stored.items.first(where: { Self.rowKey($0) == Self.rowKey(item) }) {
                merged.append(ServerListPutAnswer.Merge(id: item.id, into: held.id))
                continue
            }
            stored.items.append(item)
        }
        lists[id] = stored
        creationOrder.append(id)
        return ServerListPutAnswer(created: true, version: 1, name: name, itemCount: stored.items.count,
                                   refused: refused, merged: merged)
    }

    /// The item the server stores for an input, its clip resolved from `clips`; nil when the clip cannot be.
    private func item(from input: ServerListItemInput) -> SavedListItem? {
        var clip: SavedListClip?
        if let ref = input.clip {
            guard let resolved = clips[ref.id.lowercased()] else { return nil }
            clip = resolved
        }
        let kind = clip.map { $0.id.hasPrefix("ultra-topic:") ? "topic" : "moment" } ?? "episode"
        return SavedListItem(id: input.id.lowercased(), kind: kind, podcastUrl: input.podcastUrl,
                             episodeUrl: input.episodeUrl, episodeGuid: input.episodeGuid, title: input.title,
                             podcastTitle: input.podcastTitle, artUrl: input.artUrl, clip: clip, locked: false,
                             refused: false)
    }

    private static func rowKey(_ item: SavedListItem) -> String {
        SavedListRules.rowKey(episodeUrl: item.episodeUrl, clipId: item.clip?.id)
    }
}
