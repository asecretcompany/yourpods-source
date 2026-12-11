import XCTest
@testable import YourPods

/// The signals that make the device read a saved list again, and the in-app account deletion that
/// forgets an account's bases.
///
/// `locked` moves without the list's `version`, so a pass reads a list again only when it is marked. Two things mark one:
/// the account's Ultra state changing, which marks every list holding a moment or a topic, and Up Next's push dropping a
/// clip row `clip_not_found`, which marks the lists holding that row. Each then asks for a pass. Production assigns the
/// engine no gate, so in the app a requested pass does nothing and the next sync reads the marked lists;
/// these tests open a gate of their own to see the pass that was asked for. The engine is wired to the player manager
/// through `attach(to:)`, the call `YourPodsApp` makes, and the queue push runs for real (`syncQueueWithServer()`).
@MainActor
final class SavedListRereadSignalTests: XCTestCase {

    private let account = "listener@example.com"
    private let feed = "https://feeds.example.com/the-long-road.xml"
    private let siblingClip = "ultra-moment:3f1c0a52-0000-4000-8000-0000000000c2"
    /// Before every clock reading: a base applied then is older than any pass's index.
    private let longAgo = Date(timeIntervalSinceReferenceDate: 1)
    /// What a queue sync writes to `.standard`, cleared before and after each test.
    private static let queueKeys = ["proQueueVersion", "hasCompletedInitialQueuePull", "proQueueReadGated",
                                    "proQueueSyncCompleted", "savedQueue", "savedCurrentItem", "savedCurrentPosition",
                                    PlayerManager.proQueueSyncServerGuidsKey, PlayerManager.proQueueStateAccountKey]

    private var directory: URL!
    private var library: SavedListLibrary!
    private var engine: SavedListSyncEngine!
    private var server: FakeListServer!
    private var audioManager: AudioManager!
    private var playerManager: PlayerManager!

    override func setUp() async throws {
        try await super.setUp()
        Self.queueKeys.forEach { UserDefaults.standard.removeObject(forKey: $0) }
        audioManager = AudioManager()
        try await audioManager.awaitQueueRestoration()
        playerManager = PlayerManager(audioManager: audioManager)
        await freshLists()
    }

    override func tearDown() async throws {
        await dropLists()
        Self.queueKeys.forEach { UserDefaults.standard.removeObject(forKey: $0) }
        playerManager = nil
        audioManager = nil
        try await super.tearDown()
    }

    // MARK: - Helpers

    /// A loaded library in a new temp directory, an engine over it attached to the player manager as the app attaches it,
    /// and an empty server for the test's account.
    private func freshLists() async {
        directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("saved-list-signals-\(UUID().uuidString)", isDirectory: true)
        library = SavedListLibrary(store: SavedListFileStore(directory: directory))
        await library.load()
        XCTAssertTrue(library.isLoaded, "precondition: the library is loaded")
        engine = SavedListSyncEngine(library: library, debounce: .zero)
        engine.attach(to: playerManager)
        server = FakeListServer()
    }

    private func dropLists() async {
        server?.resume()
        await engine?.waitUntilIdle()
        await library?.flushPendingWrites()
        if let directory { try? FileManager.default.removeItem(at: directory) }
        engine = nil
        library = nil
        server = nil
        directory = nil
    }

    /// A gate of the test's own, open for its account and server. The app assigns none.
    private func openGate() {
        engine.gate = { [unowned self] in (client: self.server, account: self.account, isCurrent: { true }) }
    }

    private func episode(_ url: String) -> SavedListItemDraft {
        SavedListItemDraft(podcastUrl: feed, episodeUrl: url, episodeGuid: "ep-411", title: "411: No stated length",
                           podcastTitle: "The Long Road", artUrl: "https://cdn.example.com/long-road.jpg", clip: nil)
    }

    private func moment(_ clipId: String, of url: String) -> SavedListItemDraft {
        var draft = episode(url)
        draft.clip = SavedListClip(id: clipId, title: "A moment", startSec: 30, endSec: 90, parts: nil)
        return draft
    }

    /// A list made through the library and synced with the test's account at version 1: the server holds the same copy and
    /// the device's base names it, applied long ago. A pass reads it only when it is marked.
    private func syncedList(_ name: String, _ drafts: [SavedListItemDraft]) throws -> SavedList {
        var list = try library.create(name: name, drafts: drafts)
        list.bases[account] = SavedListBase(version: 1, name: name, itemIds: list.items.map(\.id), appliedAt: longAgo)
        library.apply(list)
        server.seed(id: list.id, name: name, version: 1, items: list.items)
        return list
    }

    private func record(_ id: String) -> SavedList? {
        library.allRecords().first { $0.id == id }
    }

    /// The lists the pass read one by one (`GET /lists/{id}`), in order.
    private func reads() -> [String] {
        server.calls.compactMap { if case .fetchList(let id) = $0 { id } else { nil } }
    }

    /// The `clip_not_found` entry of the vendored `queue-sync-clips-response.json`, through the real decoder: it names its clip.
    private func fixtureDrop() throws -> QueueDroppedItem {
        let url = try XCTUnwrap(Bundle(for: Self.self).url(forResource: "queue-sync-clips-response", withExtension: "json"))
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        let entry = try XCTUnwrap(decoder.decode(ProQueueResponse.self, from: Data(contentsOf: url)).droppedItems?.first
            .map(QueueDroppedItem.init))
        XCTAssertEqual(entry.reason, "clip_not_found", "precondition: the fixture's entry")
        XCTAssertNotNil(entry.clipId, "precondition: the entry names its clip")
        return entry
    }

    private func clipRow(_ clipId: String, of url: String) throws -> QueueItem {
        let clip = try XCTUnwrap(QueueClip(id: clipId, title: "Clip", startSec: 30, endSec: 90, parts: nil, episodeGuid: "ep-411"))
        return QueueItem.clipRow(clip, source: UltraRunSource(
            episodeGuid: "ep-411", podcastUrl: feed, audioUrl: url, episodeTitle: "411: No stated length",
            podcastTitle: "The Long Road", artworkUrl: nil, durationSeconds: 3600))
    }

    /// Up Next holds the episode and two of its clips, and the queue push is answered with `drops`: the clips a drop names
    /// by id are left out of the answer, every other row is kept. The push is the real `syncQueueWithServer()`.
    private func pushUpNext(answering drops: [QueueDroppedItem], url: String, dropped clipId: String) async throws {
        Self.queueKeys.forEach { UserDefaults.standard.removeObject(forKey: $0) }
        playerManager.clipDeclarationSwitch = { true }
        playerManager.ultraIsEnabled = { true }
        playerManager.queuePushDebounce = .zero
        let spy = QueueDeclarationSpy(rows: [], version: 5, shapeResponse: { stored in
            (stored.filter { row in !drops.contains { $0.clipId != nil && $0.clipId == row.clip?.id } }, drops)
        })
        playerManager.setSyncClient(spy, deviceId: "test-device")
        await playerManager.playbackSyncTask?.value
        audioManager.replaceQueue([
            QueueItem(id: "ep-411", title: "411: No stated length", podcastTitle: "The Long Road", audioUrl: url,
                      artworkUrl: nil, durationSeconds: 3600, positionSeconds: 0, podcastUrl: feed, pubDate: nil),
            try clipRow(clipId, of: url),
            try clipRow(siblingClip, of: url),
        ])

        await playerManager.syncQueueWithServer()

        let pushes = await spy.pushes
        XCTAssertEqual(pushes.last?.items.compactMap(\.clip?.id), [clipId, siblingClip], "precondition: both clip rows were pushed")
    }

    private func source(_ path: String) throws -> String {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        return try String(contentsOf: root.appendingPathComponent(path), encoding: .utf8)
    }

    /// The text between the braces that open at the first `{` from `marker` on.
    private func braces(after marker: String, in source: some StringProtocol) throws -> String {
        let text = String(source)
        let start = try XCTUnwrap(text.range(of: marker), "\(marker) moved: update this test")
        let opening = try XCTUnwrap(text[start.lowerBound...].firstIndex(of: "{"))
        var depth = 0
        for index in text[opening...].indices {
            if text[index] == "{" { depth += 1 }
            if text[index] == "}" { depth -= 1 }
            if depth == 0 { return String(text[text.index(after: opening)..<index]) }
        }
        XCTFail("no closing brace after \(marker)")
        return ""
    }

    // MARK: - The account's Ultra state

    /// "A client holding clip items MUST re-read its lists that hold clip items when its own Ultra state changes."
    /// `onUltraAdvisoryChanged` fires on every `/auth/session` answer; on a change the engine marks every list holding a
    /// moment or a topic and asks for a pass. A list of episodes only is not read: its `locked` is always false.
    func test_ultraChange_marksClipListsAndRequestsAPass() async throws {
        let url = "https://cdn.example.com/411.mp3"
        let withMoment = try syncedList("Moments", [episode(url), moment("ultra-moment:3f1c0a52-0000-4000-8000-0000000000c1", of: url)])
        let episodesOnly = try syncedList("Episodes", [episode("https://cdn.example.com/412.mp3")])
        openGate()

        engine.ultraAdvisoryChanged(isUltra: true, account: account)

        XCTAssertEqual(record(withMoment.id)?.needsReread, true, "the list holding a moment is marked at once")
        XCTAssertEqual(record(episodesOnly.id)?.needsReread, false, "a list of episodes only is not")
        await engine.waitUntilIdle()
        XCTAssertEqual(server.count(.fetchLists), 1, "a pass was asked for, and ran")
        XCTAssertEqual(reads(), [withMoment.id], "it read the marked list again, though its version did not move")
        XCTAssertEqual(record(withMoment.id)?.needsReread, false, "the read clears the mark")

        let app = try source("YourPods/YourPods/YourPodsApp.swift")
        let hook = try braces(after: "subscriptions.onUltraAdvisoryChanged = {", in: app)
        XCTAssertTrue(hook.contains("savedListEngine?.ultraAdvisoryChanged(isUltra: isUltra, account: account)"),
                      "every /auth/session answer reaches the engine, which tells a change from a repeat: \(hook)")
        // The app assigns no gate, so this pass waits for the next sync in the app.
        XCTAssertTrue(app.contains("// Assigning engine.gate here enables the post-edit pass."))
        XCTAssertFalse(app.contains(".gate ="), "a gate is a deliberate exception to the sync rules and needs its own sign-off")
    }

    /// `onUltraAdvisoryChanged` fires on every `/auth/session` answer, changed or not. Only an answer whose account or
    /// flag differs from the last one seen marks the clip lists and asks for a pass; the first answer after launch is a change
    /// (nothing has been seen), so a launch reads them once. Another account with the same flag is a change too. Accounts
    /// compare as `activeTierAccount` does, case-insensitively.
    func test_ultraAdvisoryRepeated_marksOnce_changeMarksAgain() async throws {
        let url = "https://cdn.example.com/411.mp3"
        let withMoment = try syncedList("Moments", [moment("ultra-moment:3f1c0a52-0000-4000-8000-0000000000c1", of: url)])
        openGate()
        let other = "someone.else@example.com"
        let answers: [(name: String, isUltra: Bool, account: String, reads: Bool)] = [
            ("the first answer after launch", true, account, true),
            ("the same answer again", true, account, false),
            ("Ultra ended for that account", false, account, true),
            ("the same flag for another account", false, other, true),
            ("that account again, spelled in capitals", false, other.uppercased(), false),
        ]
        for answer in answers {
            let readsBefore = reads().count
            let passesBefore = server.count(.fetchLists)

            engine.ultraAdvisoryChanged(isUltra: answer.isUltra, account: answer.account)
            await engine.waitUntilIdle()

            XCTAssertEqual(reads().count - readsBefore, answer.reads ? 1 : 0, "[\(answer.name)] the list read again")
            XCTAssertEqual(server.count(.fetchLists) - passesBefore, answer.reads ? 1 : 0, "[\(answer.name)] the pass asked for")
            XCTAssertEqual(record(withMoment.id)?.needsReread, false, "[\(answer.name)] no mark is left behind")
        }
        XCTAssertEqual(reads(), [withMoment.id, withMoment.id, withMoment.id], "three changes, three reads")
    }

    // MARK: - Up Next's clip_not_found drops

    /// A `clip_not_found` drop of a row Up Next holds is a signal to read again the list holding that row. The drop
    /// names its clip, so only the list holding that clip of that episode is marked: not one holding another clip of it, and
    /// not one holding the episode.
    func test_clipNotFoundDrop_marksTheListHoldingThatRow() async throws {
        let drop = try fixtureDrop()
        let clipId = try XCTUnwrap(drop.clipId)
        let holding = try syncedList("Holds the dropped moment", [moment(clipId, of: drop.episodeUrl)])
        let sibling = try syncedList("Holds another moment", [moment(siblingClip, of: drop.episodeUrl)])
        let wholeEpisode = try syncedList("Holds the episode", [episode(drop.episodeUrl)])
        openGate()

        try await pushUpNext(answering: [drop], url: drop.episodeUrl, dropped: clipId)
        await engine.waitUntilIdle()

        XCTAssertEqual(server.count(.fetchLists), 1, "a pass was asked for, and ran")
        XCTAssertEqual(reads(), [holding.id], "only the list holding the dropped row is read again")
        for list in [holding, sibling, wholeEpisode] {
            XCTAssertEqual(record(list.id)?.needsReread, false, "no mark is left behind: \(list.name)")
        }
        let app = try source("YourPods/YourPods/YourPodsApp.swift")
        XCTAssertTrue(app.contains("savedListEngine.attach(to: player)"), "the app wires the engine as this test does")
    }

    /// Every other drop marks nothing and asks for no pass: an episode deleted on the web, a clip row capped, and a
    /// `clip_not_found` entry from a server that names no clip (it names every clip row of its url, which says nothing about
    /// one list row). The first row is the control: the drop that does mark.
    func test_otherDrops_markNothing() async throws {
        let fixture = try fixtureDrop()
        let url = fixture.episodeUrl
        let clipId = try XCTUnwrap(fixture.clipId)
        let rows: [(name: String, drop: QueueDroppedItem, marks: Bool)] = [
            ("the control: clip_not_found naming its clip", fixture, true),
            ("web_deleted", QueueDroppedItem(episodeUrl: url, title: "411", guid: "ep-411", reason: "web_deleted"), false),
            ("capped, naming its clip",
             QueueDroppedItem(episodeUrl: url, title: "411", guid: "", reason: "capped", clipId: clipId), false),
            ("clip_not_found naming no clip", QueueDroppedItem(episodeUrl: url, title: "411", guid: "", reason: "clip_not_found"),
             false),
        ]
        for (index, row) in rows.enumerated() {
            if index > 0 {
                await dropLists()
                await freshLists()
            }
            let holding = try syncedList("Holds the moment", [moment(clipId, of: url)])
            let wholeEpisode = try syncedList("Holds the episode", [episode(url)])
            openGate()

            try await pushUpNext(answering: [row.drop], url: url, dropped: clipId)
            await engine.waitUntilIdle()

            XCTAssertEqual(reads(), row.marks ? [holding.id] : [], "[\(row.name)] the lists read again")
            if !row.marks {
                XCTAssertEqual(server.calls, [], "[\(row.name)] no pass was asked for")
                XCTAssertEqual(record(holding.id)?.needsReread, false, "[\(row.name)]")
                XCTAssertEqual(record(wholeEpisode.id)?.needsReread, false, "[\(row.name)]")
            }
        }
    }

    // MARK: - Account deletion

    /// An account deleted in the app (`POST /account/delete`) forgets its key on every list: a tombstone owed
    /// only to it is purged, since its DELETE can never go out, and no list keeps a base for an account that is gone. The
    /// key is the deleted profile's own server host and the Firebase UID signed in at the deletion, which is made signed in to that
    /// account. It is read before the remote delete and the sign-out, and kept for a retry, which is signed out by then. An account
    /// made again with the same email is a new UID, so its first pass uploads the lists and purges none. The first row is the
    /// control: without the forget, the tombstone waits for a DELETE that never goes.
    func test_accountDeletion_forgetsBases_soARecreatedAccountPurgesNothing() async throws {
        // The view's deletion path: the deleted profile's key, read while its account is signed in and kept in the view's state;
        // forgotten once the remote delete is confirmed, on the first try and on the retry that skips the remote call, before the
        // profile goes.
        let view = try source("YourPods/YourPods/Views/ProfileSelectionView.swift")
        XCTAssertTrue(view.contains("@State private var deletedListAccount: String?"), "the key survives to the retry")
        let deletion = try braces(after: "private func performAccountDeletion() async {", in: view)
        let read = try XCTUnwrap(deletion.range(of: "playerManager.savedListEngine?.accountKey(for: profile)"),
                                 "the key is the deleted profile's own, with the Firebase UID signed in now")
        let remote = try XCTUnwrap(deletion.range(of: "try await proClient.deleteAccount("))
        let forget = try XCTUnwrap(deletion.range(of: "playerManager.savedListEngine?.library.forgetAccount(deletedListAccount)"),
                                   "the deletion forgets the key it read")
        let signOut = try XCTUnwrap(deletion.range(of: "await FirebaseAuthProvider().signOut()"))
        let local = try XCTUnwrap(deletion.range(of: "try await accountCleanup.finishLocal"))
        XCTAssertLessThan(read.lowerBound, remote.lowerBound, "read before the remote delete, while the account is signed in")
        XCTAssertLessThan(remote.lowerBound, forget.lowerBound, "forgotten after the remote delete is confirmed")
        XCTAssertLessThan(forget.lowerBound, signOut.lowerBound, "with the key read before the sign-out")
        XCTAssertLessThan(forget.lowerBound, local.lowerBound, "before the profile is cleared")
        let firstTryOnly = try braces(after: "if !accountCleanup.needsLocalCleanup {", in: deletion)
        XCTAssertFalse(firstTryOnly.contains("forgetAccount("), "the retry, which skips the remote call, forgets too")
        // A pass still out at the deletion may apply a base for the account after the first forget, so the
        // key is forgotten once more after the local cleanup. Idempotent.
        let forgetCall = "playerManager.savedListEngine?.library.forgetAccount(deletedListAccount)"
        XCTAssertEqual(deletion.components(separatedBy: forgetCall).count - 1, 2, "forgotten twice")
        let again = try XCTUnwrap(deletion.range(of: forgetCall, options: .backwards))
        XCTAssertLessThan(local.upperBound, again.lowerBound, "the second time after the local cleanup")
        XCTAssertFalse(deletion.contains("profile.username"), "never the email: it names neither a server nor one life of an account")
        XCTAssertFalse(deletion.contains("activeTierAccount"), "never the active profile's: it need not be the deleted one")

        let deletedProfile = ServerProfile(name: "YourPods", baseUrl: "https://api.yourpods.app", username: "Listener@Example.com",
                                           deviceId: "test-device", profileType: .yourpodsPro)
        let rows: [(name: String, forget: Bool)] = [
            ("the control: not forgotten", false),
            ("forgotten at the deletion", true),
        ]
        for (index, row) in rows.enumerated() {
            if index > 0 {
                await dropLists()
                await freshLists()
            }
            let signedIn = SavedListSyncEngine(library: library, debounce: .zero, firebaseUID: { "uid-deleted" })
            let deleted = try XCTUnwrap(signedIn.accountKey(for: deletedProfile), "the deleted account's key")
            var kept = try library.create(name: "Synced before the deletion", drafts: [episode("https://cdn.example.com/411.mp3")])
            kept.bases[deleted] = SavedListBase(version: 1, name: kept.name, itemIds: kept.items.map(\.id), appliedAt: longAgo)
            library.apply(kept)
            var owed = try library.create(name: "Deleted here, owed to the account", drafts: [])
            owed.bases[deleted] = SavedListBase(version: 1, name: owed.name, itemIds: [], appliedAt: longAgo)
            library.apply(owed)
            library.delete(owed.id)
            if row.forget {
                try XCTUnwrap(playerManager.savedListEngine, "the deletion reaches the engine through the player manager")
                    .library.forgetAccount(deleted)
            }
            XCTAssertEqual(record(owed.id) == nil, row.forget, "[\(row.name)] the tombstone owed only to the deleted account")
            XCTAssertEqual(record(kept.id)?.bases[deleted] == nil, row.forget, "[\(row.name)] the deleted account's base")

            let madeAgain = SavedListSyncEngine(library: library, debounce: .zero, firebaseUID: { "uid-made-again" })
            let newAccount = try XCTUnwrap(madeAgain.accountKey(for: deletedProfile))
            XCTAssertNotEqual(newAccount, deleted, "[\(row.name)] the account made again with the same email is another account")
            let recreated = FakeListServer()
            await madeAgain.sync(using: recreated, account: newAccount, isCurrent: { true })

            XCTAssertNotNil(record(kept.id), "[\(row.name)] the list is kept")
            XCTAssertEqual(recreated.lists[kept.id]?.items, kept.items, "[\(row.name)] and uploaded to the account made again")
            XCTAssertNotNil(record(kept.id)?.bases[newAccount], "[\(row.name)] under its base")
            XCTAssertNil(recreated.lists[owed.id], "[\(row.name)] a list deleted here is never uploaded")
        }
    }
}
