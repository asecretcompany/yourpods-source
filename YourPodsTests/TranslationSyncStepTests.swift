// YourPodsTests/TranslationSyncStepTests.swift
import XCTest
import SwiftData
@testable import YourPods

/// Cancels the task the caller runs in. A fake client or a library hook calls it from inside a network call or a settlement,
/// so the step sees the cancellation arrive exactly where a lifecycle handler's would: while it awaits.
private func cancelTheRunningTask() {
    withUnsafeCurrentTask { $0?.cancel() }
}

/// Makes the profile the step started for no longer the active one, the way a profile switch or a deletion would mid-sync.
private func switchAwayFromTheProfile() {
    UserDefaults.standard.set("another-profile", forKey: "activeProfileId")
}

/// The sync step for translations (`ProSyncOrchestrator.syncTranslations`): pull the delta with a
/// per-profile cursor, push this profile's records, and settle the answer. The library is wired the way the app wires it
/// (`TranslationLibrary(store:settings:)`), so the active profile and `proSyncWritesBlocked` reach it exactly as in the app.
@MainActor
final class TranslationSyncStepTests: XCTestCase {
    private let profileId = "test-profile-translation-sync"
    private let feed = "https://feeds.example.com/show.xml"
    private var settings: SettingsManager!
    private var directory: URL!
    private var library: TranslationLibrary!

    override func setUp() async throws {
        try await super.setUp()
        let profile = ServerProfile(id: profileId, name: "Pro Test", baseUrl: "https://api.yourpods.app",
                                    username: "translation-sync-test", deviceId: "test-device",
                                    profileType: .yourpodsPro, proProfileName: "translationsynctest")
        UserDefaults.standard.set(try JSONEncoder().encode([profile]), forKey: "serverProfiles")
        UserDefaults.standard.set(profileId, forKey: "activeProfileId")
        UserDefaults.standard.removeObject(forKey: SettingsManager.translationsCursorKey(profileId: profileId))
        settings = SettingsManager.withTestAccounts()
        // A save reads the verdict, and another class's leaked `false` would make it local.
        settings.forgetProVerdict()
        resetLibrary()
    }

    override func tearDown() async throws {
        // The verdict is not optional cleanup: the 402 tests write a free verdict into `UserDefaults.standard`, and a leaked
        // `false` makes `proSyncWritesBlocked` true for every later class on the same account, or with no active profile.
        settings.forgetProVerdict()
        for key in ["serverProfiles", "activeProfileId", "translationsSyncedAt",
                    SettingsManager.translationsCursorKey(profileId: profileId)] {
            UserDefaults.standard.removeObject(forKey: key)
        }
        try? FileManager.default.removeItem(at: directory)
        library = nil
        settings = nil
        try await super.tearDown()
    }

    /// A fresh directory and a fresh library built the same way (a store caches its index, so deleting the directory alone
    /// is not a reset).
    private func resetLibrary() {
        if let directory { try? FileManager.default.removeItem(at: directory) }
        directory = FileManager.default.temporaryDirectory.appendingPathComponent("TranslationSyncStepTests-\(UUID().uuidString)")
        library = TranslationLibrary(store: TranslationRecordStore(directory: directory), settings: settings)
    }

    private func record(_ n: Int, lang: String = "nl", at stamp: String = "2026-10-16T18:00:00.000Z") -> TranslationRecord {
        TranslationRecord(feedUrl: feed, guid: "ep-\(n)", enclosureUrl: "https://cdn.example.com/\(n).mp3", kind: .translation,
                          lang: lang, updatedAt: stamp, text: TranslationText(title: "Titel \(n)"))
    }

    private func episodeRef(_ n: Int) throws -> TranslationEpisodeRef {
        try XCTUnwrap(TranslationEpisodeRef(feedUrl: feed, guid: "ep-\(n)", audioUrl: "https://cdn.example.com/\(n).mp3"))
    }

    private func source(_ path: String) throws -> String {
        var root = URL(fileURLWithPath: #filePath)
        root.deleteLastPathComponent(); root.deleteLastPathComponent()
        return try String(contentsOf: root.appendingPathComponent(path), encoding: .utf8)
    }

    private func run(_ client: FakeTranslationSyncClient) async {
        await run(client, bindingAtStart: profileId)
    }

    private func run(_ client: FakeTranslationSyncClient, bindingAtStart: String?) async {
        await ProSyncOrchestrator(client: client).syncTranslations(library: library, settingsManager: settings, bindingAtStart: bindingAtStart)
    }

    /// Runs the step in a task of its own, so a cancellation raised inside it reaches the step and not this test.
    private func runInATask(_ client: FakeTranslationSyncClient) async {
        let task = Task { @MainActor in await self.run(client) }
        await task.value
    }

    /// Every record on disk, whatever its binding: a second store over the same directory reads the files.
    private func storedOnDisk() async -> [StoredTranslation] {
        await TranslationRecordStore(directory: directory).all()
    }

    private func titleOnDisk(ofEpisode n: Int) async -> String? {
        let all = await storedOnDisk()
        return all.first { $0.record.guid == "ep-\(n)" }?.record.text?.title
    }

    /// The error a reply that does not decode throws, made by decoding it.
    private func decodingFailure<T: Decodable>(_ type: T.Type, from json: String) -> Error {
        do {
            _ = try JSONDecoder().decode(type, from: Data(json.utf8))
            XCTFail("\(json) was expected not to decode")
            return CancellationError()
        } catch {
            return error
        }
    }

    // MARK: Pull, then push

    func test_step_pullsThenPushes_thisProfilesDirtyRecords_twentyAtATime_andCleansThem() async {
        for n in 0..<25 { await library.save(record(n)) }
        let client = FakeTranslationSyncClient()
        await run(client)
        let calls = await client.calls; let pushed = await client.pushed
        XCTAssertEqual(calls, ["pull", "push", "push"]); XCTAssertEqual(pushed.map(\.count), [20, 5])
        XCTAssertTrue(pushed.flatMap { $0 }.allSatisfy { $0.updatedAt != nil }, "every pushed item carries updatedAt")
        let pending = await library.pending(binding: profileId)
        XCTAssertEqual(pending, [])
    }

    /// A page may end early at the 8 MiB text budget with `hasMore: true` and fewer than 500 items; only `hasMore: false` stops.
    func test_pull_pagesWhileHasMore_evenOnAShortPage_echoingEachCursorVerbatim_perProfile() async {
        let client = FakeTranslationSyncClient(pages: [
            .success(TranslationsDeltaResponse(items: [record(1), record(2)], syncedAt: "2026-10-16T18:00:00.000001Z", hasMore: true)),
            .success(TranslationsDeltaResponse(items: [record(3)], syncedAt: "2026-10-16T18:00:00.1Z", hasMore: nil)),   // absent reads false
        ])
        await run(client)
        let since = await client.pulledSince
        XCTAssertEqual(since, [nil, "2026-10-16T18:00:00.000001Z"])
        XCTAssertEqual(settings.translationsSyncedAt(profileId: profileId), "2026-10-16T18:00:00.1Z", "stored as received")
        XCTAssertNil(UserDefaults.standard.string(forKey: "translationsSyncedAt"), "never a global cursor")
    }

    func test_EDGE_pull_stopsOnAStuckCursor_andAtThePageCap() async {
        settings.setTranslationsSyncedAt("c", profileId: profileId)
        let stuck = FakeTranslationSyncClient(pages: [.success(TranslationsDeltaResponse(items: [], syncedAt: "c", hasMore: true)),
                                                      .success(TranslationsDeltaResponse(items: [], syncedAt: "c", hasMore: true))])
        await run(stuck)
        let stuckPulls = await stuck.calls.filter { $0 == "pull" }.count
        XCTAssertEqual(stuckPulls, 1, "the cursor did not move: stop this cycle")
        settings.setTranslationsSyncedAt("start", profileId: profileId)
        let endless = FakeTranslationSyncClient(pages: (0..<30).map { .success(TranslationsDeltaResponse(items: [], syncedAt: "c\($0)", hasMore: true)) })
        await run(endless)
        let endlessPulls = await endless.calls.filter { $0 == "pull" }.count
        XCTAssertEqual(endlessPulls, ProSyncOrchestrator.maxTranslationPagesPerCycle)
    }

    /// A stuck cursor or the page cap ends the pull, not the step: the push still runs, because the client's own rule and the
    /// server's `updatedAt` guard make an unfinished pull safe.
    func test_EDGE_aPullThatStopsEarly_stillLetsThePushRun() async {
        await library.save(record(1))
        settings.setTranslationsSyncedAt("c", profileId: profileId)
        let client = FakeTranslationSyncClient(pages: [.success(TranslationsDeltaResponse(items: [], syncedAt: "c", hasMore: true))])
        await run(client)
        let calls = await client.calls
        XCTAssertEqual(calls, ["pull", "push"])
    }

    func test_thePushReplysSyncedAt_isNeverStoredAsTheCursor() async {
        settings.setTranslationsSyncedAt("from-the-delta", profileId: profileId)
        await library.save(record(1))
        let client = FakeTranslationSyncClient(pages: [.success(TranslationsDeltaResponse(items: [], syncedAt: "from-the-delta", hasMore: false))],
                                               pushReplies: [.success(TranslationsPushResponse(synced: 1, syncedAt: "from-the-push"))])
        await run(client)
        XCTAssertEqual(settings.translationsSyncedAt(profileId: profileId), "from-the-delta", "the push's syncedAt is not a cursor")
    }

    /// The settle window re-delivers a young tombstone after the listener translated again.
    func test_Scenario_aRedeliveredTombstone_doesNotDeleteATranslationMadeAgainAfterIt() async throws {
        await library.save(record(1, at: "2026-10-16T18:10:00.000Z"))
        let old = TranslationRecord.tombstone(of: record(1), updatedAt: "2026-10-16T18:05:00.000Z")
        let client = FakeTranslationSyncClient(pages: [.success(TranslationsDeltaResponse(items: [old], syncedAt: "c", hasMore: false))])
        await run(client)
        let episode = try episodeRef(1)
        let stored = await library.record(for: episode, kind: .translation, lang: "nl")
        XCTAssertEqual(stored?.record.updatedAt, "2026-10-16T18:10:00.000Z")
        let pushed = await client.pushed
        XCTAssertEqual(pushed.first?.count, 1, "the newer record still goes up")
    }

    // MARK: Push replies

    func test_push_aDroppedItemIsNotResent_untilItChanges_whateverTheCode() async {
        for code in ["too_large", "translation_limit", "bad_identity"] {
            resetLibrary()
            await library.save(record(1)); await library.save(record(2))
            let first = FakeTranslationSyncClient(pushReplies: [.success(TranslationsPushResponse(synced: 1, dropped: 1, errors: [.init(index: 0, code: code)]))])
            await run(first)
            let firstPushed = await first.pushed
            let remembered = await storedOnDisk().filter { $0.dropCode != nil }
            XCTAssertEqual(remembered.map(\.dropCode), [code], "\(code): remembered on the record the reply's index names")
            XCTAssertEqual(remembered.first?.record.guid, firstPushed.first?.first?.guid, "\(code): index 0 is the first record pushed")
            let second = FakeTranslationSyncClient()
            await run(second)
            let calls = await second.calls
            XCTAssertEqual(calls, ["pull"], "\(code): never retried unchanged")
        }
    }

    func test_push_aDroppedItem_isSentAgain_onceItChanges() async {
        await library.save(record(1, at: "2026-10-16T18:00:01.000Z")); await library.save(record(2, at: "2026-10-16T18:00:02.000Z"))
        await run(FakeTranslationSyncClient(pushReplies: [.success(TranslationsPushResponse(synced: 1, dropped: 1, errors: [.init(index: 0, code: "too_large")]))]))
        await library.save(record(1, at: "2026-10-16T18:30:00.000Z"))            // edited: a new stamp
        let again = FakeTranslationSyncClient()
        await run(again)
        let pushed = await again.pushed
        XCTAssertEqual(pushed.map { $0.map(\.guid) }, [["ep-1"]], "only the record that changed goes up again")
    }

    func test_push_stale_readsEachPushedEpisodeBack_andTheServersCopyWins() async throws {
        await library.save(record(1))
        var theirs = record(1, at: "2026-10-16T19:00:00.000Z"); theirs.text = TranslationText(title: "Theirs")
        let client = FakeTranslationSyncClient(pushReplies: [.success(TranslationsPushResponse(synced: 0, stale: 1))], byEpisode: [theirs])
        await run(client)
        let calls = await client.calls
        XCTAssertEqual(calls, ["pull", "push", "episode"])
        let episode = try episodeRef(1)
        let stored = await library.record(for: episode, kind: .translation, lang: "nl")
        XCTAssertEqual(stored?.record.text?.title, "Theirs"); XCTAssertEqual(stored?.dirty, false)
    }

    /// A remove tombstones both identities of an episode, so a stale answer is routine and its two tombstones are one episode:
    /// one by-episode read, not two. The answer holds no live copy, so both tombstones are forgotten.
    func test_Scenario_aRemovesTwoTombstones_areOneEpisode_andCostOneRead() async throws {
        await library.save(record(1))
        await run(FakeTranslationSyncClient())                                      // record 1 goes up
        let episode = try episodeRef(1)
        await library.remove(episode, kind: .translation, lang: "nl")
        let tombstones = await library.pending(binding: profileId)
        XCTAssertEqual(tombstones.count, 2, "precondition: both identities are tombstoned")
        let client = FakeTranslationSyncClient(pushReplies: [.success(TranslationsPushResponse(synced: 1, stale: 1))])
        await run(client)
        let calls = await client.calls
        XCTAssertEqual(calls, ["pull", "push", "episode"], "one read for the episode, whatever its identities")
        let pending = await library.pending(binding: profileId)
        XCTAssertEqual(pending, [], "the server holds a newer delete: both tombstones are forgotten")
    }

    func test_push_stale_readsEachDistinctEpisodeOnce_andSkipsTheItemsTheServerDropped() async {
        await library.save(record(1, at: "2026-10-16T18:00:01.000Z")); await library.save(record(2, at: "2026-10-16T18:00:02.000Z"))
        await library.save(record(3, at: "2026-10-16T18:00:03.000Z"))
        // Index 0 (episode 1) was dropped; episodes 2 and 3 are the stale ones' possible owners.
        let client = FakeTranslationSyncClient(pushReplies: [.success(TranslationsPushResponse(synced: 1, stale: 1, dropped: 1, errors: [.init(index: 0, code: "too_large")]))])
        await run(client)
        let queries = await client.episodeQueries
        XCTAssertEqual(queries.sorted(), ["\(feed)|ep-2|https://cdn.example.com/2.mp3", "\(feed)|ep-3|https://cdn.example.com/3.mp3"],
                       "one read per distinct episode, and none for the dropped one")
    }

    /// Items past the server's batch cap are counted in `dropped` with
    /// no `errors[]` entry. They were never looked at, so they stay pending and go out next cycle; only an item with a code is
    /// terminal. A server whose cap is below the client's 20 must not make the tail vanish.
    func test_push_itemsPastTheServersCap_areDroppedWithoutACode_andStayPendingForTheNextCycle() async {
        for n in 0..<5 { await library.save(record(n, at: String(format: "2026-10-16T18:00:%02d.000Z", n))) }
        // Cap 2: indexes 0 and 1 taken; 2, 3 and 4 only counted.
        let client = FakeTranslationSyncClient(pushReplies: [.success(TranslationsPushResponse(synced: 2, dropped: 3, errors: []))])
        await run(client)
        var pending = await library.pending(binding: profileId)
        XCTAssertEqual(pending.compactMap(\.record.guid), ["ep-2", "ep-3", "ep-4"], "the tail is neither clean nor remembered as dropped")
        XCTAssertTrue(pending.allSatisfy { $0.dropCode == nil })
        let next = FakeTranslationSyncClient(pushReplies: [.success(TranslationsPushResponse(synced: 2, dropped: 1, errors: []))])
        await run(next)
        let pushed = await next.pushed
        XCTAssertEqual(pushed.map { $0.compactMap(\.guid) }, [["ep-2", "ep-3", "ep-4"]], "the next cycle sends them again")
        pending = await library.pending(binding: profileId)
        XCTAssertEqual(pending.compactMap(\.record.guid), ["ep-4"])
    }

    func test_push_aCodedDrop_isTerminal_whileTheOverflowBesideIt_staysPending_andIsNeverReadBack() async {
        for n in 0..<5 { await library.save(record(n, at: String(format: "2026-10-16T18:00:%02d.000Z", n))) }
        // Cap 3 and index 0 refused: dropped = 1 coded + 2 overflow (indexes 3 and 4). One accepted item was stale.
        let client = FakeTranslationSyncClient(pushReplies: [.success(TranslationsPushResponse(
            synced: 2, stale: 1, dropped: 3, errors: [.init(index: 0, code: "too_large")]))])
        await run(client)
        let pending = await library.pending(binding: profileId)
        XCTAssertEqual(pending.compactMap(\.record.guid), ["ep-3", "ep-4"])
        let onDisk = await storedOnDisk()
        XCTAssertEqual(onDisk.first { $0.record.guid == "ep-0" }?.dropCode, "too_large")
        let queries = await client.episodeQueries
        XCTAssertEqual(queries.sorted(), ["\(feed)|ep-1|https://cdn.example.com/1.mp3", "\(feed)|ep-2|https://cdn.example.com/2.mp3"],
                       "the read-back covers the taken items only: not the coded drop, not the overflow")
    }

    /// A page of up to 500 rows is applied row by row, with store hops between them, and a profile deleted on the
    /// way releases only what is written by then. A row written after that would be bound to a profile that no longer exists,
    /// and no release would ever target it. The profile is re-checked before each write; the library hook switches it at the gap
    /// between a row's read and its write.
    func test_Scenario_aProfileDeletedWhileAPageIsApplied_leavesNoRecordBoundToIt() async {
        let client = FakeTranslationSyncClient(pages: [
            .success(TranslationsDeltaResponse(items: [record(1), record(2), record(3)], syncedAt: "c1", hasMore: false)),
        ])
        // The profile goes at the second row's gap: the first row is written for a profile that was still active.
        let gaps = GapCounter()
        library.readWriteGapHook = { gaps.count += 1; if gaps.count == 2 { switchAwayFromTheProfile() } }
        await run(client)
        let left = await storedOnDisk()
        XCTAssertEqual(left.compactMap(\.record.guid), ["ep-1"], "row 1 landed before the switch; rows 2 and 3 are not written for a profile that is gone")
        XCTAssertNil(settings.translationsSyncedAt(profileId: profileId), "and the page's cursor is not stored")
    }

    /// A page whose rows the library could not write keeps its cursor, so the next cycle pulls it again, and the pull
    /// stops there (the same `since` would answer the same page). The push still runs.
    func test_pull_aPageItCouldNotWrite_keepsTheCursor_stopsThePull_andLetsThePushRun() async throws {
        // A file that cannot be read (mode 000: the protection kind of error) keeps the store unloaded; this store re-reads at every
        // call and never gives up.
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let locked = directory.appendingPathComponent("locked.json")
        try Data("x".utf8).write(to: locked)
        try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: locked.path)
        library = TranslationLibrary(store: TranslationRecordStore(directory: directory, retryInterval: 0, maxReadAttempts: 1_000), settings: settings)
        await library.save(record(9))                                          // unloaded: refuses nothing, `put` writes
        let client = FakeTranslationSyncClient(pages: [
            .success(TranslationsDeltaResponse(items: [record(1)], syncedAt: "c1", hasMore: true)),
            .success(TranslationsDeltaResponse(items: [record(2)], syncedAt: "c2", hasMore: false)),
        ])
        await run(client)
        let calls = await client.calls
        XCTAssertEqual(calls, ["pull", "push"], "the same cursor would answer the same page, so the pull stops; the push still runs")
        XCTAssertNil(settings.translationsSyncedAt(profileId: profileId), "the page was not stored whole, so its cursor is not stored")
        // The listing works again: the same page lands, and its cursor is stored.
        try FileManager.default.removeItem(at: locked)
        let again = FakeTranslationSyncClient(pages: [.success(TranslationsDeltaResponse(items: [record(1)], syncedAt: "c1", hasMore: false))])
        await run(again)
        XCTAssertEqual(settings.translationsSyncedAt(profileId: profileId), "c1")
        let title = await titleOnDisk(ofEpisode: 1)
        XCTAssertEqual(title, "Titel 1")
    }

    /// Over 1 MiB is a 413. A lone record is terminal; a batch is re-sent one by one.
    func test_push_413_onALoneRecord_isRememberedAsTooLarge_andNeverResent() async {
        for n in 0..<21 { await library.save(record(n, at: String(format: "2026-10-16T18:00:%02d.000Z", n))) }
        let client = FakeTranslationSyncClient(pushReplies: [.success(TranslationsPushResponse(synced: 20)), .failure(YourPodsProError.httpError(413))])
        await run(client)
        let pushed = await client.pushed
        XCTAssertEqual(pushed.map(\.count), [20, 1], "a lone record refused with 413 is not tried again: the next reply would not be a refusal")
        let pending = await library.pending(binding: profileId)
        XCTAssertEqual(pending, [])
        let second = FakeTranslationSyncClient()
        await run(second)
        let calls = await second.calls
        XCTAssertEqual(calls, ["pull"], "the 413 record is not re-sent unchanged")
    }

    func test_push_413_onABatch_resendsItsRecordsOneByOne() async {
        await library.save(record(1)); await library.save(record(2))
        let client = FakeTranslationSyncClient(pushReplies: [.failure(YourPodsProError.httpError(413)), .success(TranslationsPushResponse(synced: 1)),
                                                             .failure(YourPodsProError.httpError(413))])
        await run(client)
        let pushed = await client.pushed
        XCTAssertEqual(pushed.map(\.count), [2, 1, 1])
        let pending = await library.pending(binding: profileId)
        XCTAssertEqual(pending, [], "one went up, the other is terminal too_large")
    }

    /// A 5xx, a dropped connection or any other failure is not a verdict on the records: nothing is settled, and the next
    /// cycle sends them again.
    func test_push_anyOtherFailure_settlesNothing_andStopsTheStep() async {
        for n in 0..<25 { await library.save(record(n)) }
        let client = FakeTranslationSyncClient(pushReplies: [.failure(YourPodsProError.serverError(500))])
        await run(client)
        let calls = await client.calls
        XCTAssertEqual(calls, ["pull", "push"], "the second batch is not tried after a failure")
        let pending = await library.pending(binding: profileId)
        XCTAssertEqual(pending.count, 25)
    }

    // MARK: Replies that do not decode

    /// A 2xx reply whose fields do not decode throws after the server has already written the items. That is "outcome
    /// unknown": nothing is marked pushed or dropped, nothing is released, and the next cycle sends the batch again (the server's
    /// `updatedAt` guard makes that idempotent).
    func test_Scenario_aPushReplyThatDoesNotDecode_settlesNothing_andIsRetriedNextCycle() async {
        for n in 0..<25 { await library.save(record(n)) }
        let broken = decodingFailure(TranslationsPushResponse.self, from: #"{"synced": 20, "errors": "not a list"}"#)
        let client = FakeTranslationSyncClient(pushReplies: [.failure(broken)])
        await run(client)
        let calls = await client.calls
        XCTAssertEqual(calls, ["pull", "push"])
        let pending = await library.pending(binding: profileId)
        XCTAssertEqual(pending.count, 25, "nothing marked pushed, and nothing classified as too_large or dropped")
        let next = FakeTranslationSyncClient()
        await run(next)
        let pushed = await next.pushed
        XCTAssertEqual(pushed.map(\.count), [20, 5], "the whole batch goes up again")
        let left = await library.pending(binding: profileId)
        XCTAssertEqual(left, [])
    }

    /// A delta whose envelope is wrong-typed (`syncedAt` as a number) is a failed pull: nothing is applied, the
    /// cursor stays, and the push waits for a pull that works.
    func test_Scenario_aDeltaEnvelopeThatDoesNotDecode_isAFailedPull() async {
        settings.setTranslationsSyncedAt("before", profileId: profileId)
        await library.save(record(1))
        let broken = decodingFailure(TranslationsDeltaResponse.self, from: #"{"items": [], "syncedAt": 5, "hasMore": false}"#)
        let client = FakeTranslationSyncClient(pages: [.failure(broken)])
        await run(client)
        let calls = await client.calls
        XCTAssertEqual(calls, ["pull"])
        XCTAssertEqual(settings.translationsSyncedAt(profileId: profileId), "before")
        let pending = await library.pending(binding: profileId)
        XCTAssertEqual(pending.count, 1)
    }

    // MARK: Gates

    func test_pull402_recordsTheVerdict_andPushesNothing() async {
        await library.save(record(1))
        let client = FakeTranslationSyncClient(pages: [.failure(YourPodsProError.subscriptionRequired(nil))])
        await run(client)
        let calls = await client.calls
        XCTAssertEqual(calls, ["pull"]); XCTAssertTrue(settings.proSyncWritesBlocked)
    }

    func test_push402_recordsTheVerdict_andLeavesTheRecordsWaiting() async {
        for n in 0..<25 { await library.save(record(n)) }
        let client = FakeTranslationSyncClient(pushReplies: [.failure(YourPodsProError.subscriptionRequired(nil))])
        await run(client)
        let calls = await client.calls
        XCTAssertEqual(calls, ["pull", "push"], "the second batch is not tried")
        XCTAssertTrue(settings.proSyncWritesBlocked)
        let pending = await library.pending(binding: profileId)
        XCTAssertEqual(pending.count, 25, "records stay waiting until the tier verdict changes")
    }

    func test_EDGE_aServerWithoutTheRoutes_404_isLoggedAndSkipped_cursorUnchanged() async {
        await library.save(record(1))
        settings.setTranslationsSyncedAt("before", profileId: profileId)
        let client = FakeTranslationSyncClient(pages: [.failure(YourPodsProError.httpError(404))])
        await run(client)
        let calls = await client.calls
        XCTAssertEqual(calls, ["pull"]); XCTAssertEqual(settings.translationsSyncedAt(profileId: profileId), "before")
        let pending = await library.pending(binding: profileId)
        XCTAssertEqual(pending.count, 1, "kept for when the server answers")
    }

    func test_step_doesNothing_whenTheProfileChangedSinceTheSyncStarted() async {
        await library.save(record(1))
        let client = FakeTranslationSyncClient()
        await run(client, bindingAtStart: "another-profile")
        let calls = await client.calls
        XCTAssertEqual(calls, [])
    }

    func test_step_doesNothing_whileProWritesAreBlocked() async {
        settings.recordProVerdict(isPro: false)
        let client = FakeTranslationSyncClient()
        await run(client)
        let calls = await client.calls
        XCTAssertEqual(calls, [], "below Pro the app makes no translation call")
    }

    /// The verdict can turn free while the pull is in flight (a 402 on another surface): the push does not follow it.
    func test_step_doesNotPush_ifProWritesBecomeBlockedDuringThePull() async {
        await library.save(record(1))
        let client = FakeTranslationSyncClient()
        await client.setWhileAnswering { name in
            if name == "pull" { UserDefaults.standard.set(false, forKey: SettingsManager.proServerVerdictKey) }
        }
        await run(client)
        let calls = await client.calls
        XCTAssertEqual(calls, ["pull"])
    }

    func test_step_doesNothing_withoutALibrary_aStartingProfile_orAYourPodsProProfile() async throws {
        await library.save(record(1))
        let client = FakeTranslationSyncClient()
        await ProSyncOrchestrator(client: client).syncTranslations(library: nil, settingsManager: settings, bindingAtStart: profileId)
        let withoutLibrary = await client.calls
        XCTAssertEqual(withoutLibrary, [], "no library")
        await run(client, bindingAtStart: nil)
        let withoutBinding = await client.calls
        XCTAssertEqual(withoutBinding, [], "no profile was active when the sync started")
        let nextcloud = ServerProfile(id: profileId, name: "Nextcloud", baseUrl: "https://cloud.example.com", profileType: .gpodder)
        UserDefaults.standard.set(try JSONEncoder().encode([nextcloud]), forKey: "serverProfiles")
        await run(client)
        let underAnotherProfileType = await client.calls
        XCTAssertEqual(underAnotherProfileType, [], "only a YourPods profile syncs translations")
    }

    /// The Sync tier binds nothing. A local record joins when its episode is opened under
    /// Pro (`adoptUnbound`, the one join path) and goes up on the next Pro sync. The sync alone joins nothing.
    func test_Scenario_aSyncTierTranslation_staysLocal_andGoesUpOnlyAfterItsEpisodeIsOpenedUnderPro() async throws {
        settings.recordProVerdict(isPro: false)
        await library.save(record(1))
        let episode = try episodeRef(1)
        let localStored = await library.record(for: episode, kind: .translation, lang: "nl")
        let local = try XCTUnwrap(localStored)
        XCTAssertNil(local.binding); XCTAssertFalse(local.dirty)
        let blocked = FakeTranslationSyncClient()
        await run(blocked)
        let blockedCalls = await blocked.calls
        XCTAssertEqual(blockedCalls, [], "never pushed while Pro writes are blocked")
        settings.recordProVerdict(isPro: true)
        let unopened = FakeTranslationSyncClient()
        await run(unopened)
        let unopenedCalls = await unopened.calls
        XCTAssertEqual(unopenedCalls, ["pull"], "not joined until its episode is opened")
        await library.adoptUnbound(for: episode)
        let opened = FakeTranslationSyncClient()
        await run(opened)
        let pushed = await opened.pushed
        XCTAssertEqual(pushed.map { $0.map(\.guid) }, [["ep-1"]])
        let joined = await library.record(for: episode, kind: .translation, lang: "nl")
        XCTAssertEqual(joined?.binding, profileId); XCTAssertEqual(joined?.dirty, false)
    }

    // MARK: Cancellation and a profile change mid-sync
    //
    // A lifecycle handler cancels the sync and the listener can switch or delete the profile while a request is in flight.
    // After each network await, and before any library write, the step re-checks both, so a sync that straddles either one
    // writes nothing for a profile that is gone. The fake client raises the event from inside its call.

    func test_Scenario_cancelledDuringThePull_appliesNothing_storesNoCursor_andPushesNothing() async {
        await library.save(record(1))
        let client = FakeTranslationSyncClient(pages: [.success(TranslationsDeltaResponse(items: [record(5)], syncedAt: "c1", hasMore: false))])
        await client.setWhileAnswering { name in if name == "pull" { cancelTheRunningTask() } }
        await runInATask(client)
        let calls = await client.calls
        XCTAssertEqual(calls, ["pull"])
        XCTAssertNil(settings.translationsSyncedAt(profileId: profileId), "the cursor must not pass a page that was never applied")
        let fifth = await titleOnDisk(ofEpisode: 5)
        XCTAssertNil(fifth, "the page is not applied after the cancellation")
    }

    func test_Scenario_cancelledWhileAPageIsApplied_storesItsCursor_butPagesNoFurther() async {
        await library.save(record(1))
        library.readWriteGapHook = { [weak library] in library?.readWriteGapHook = nil; cancelTheRunningTask() }
        let client = FakeTranslationSyncClient(pages: [
            .success(TranslationsDeltaResponse(items: [record(5)], syncedAt: "c1", hasMore: true)),
            .success(TranslationsDeltaResponse(items: [record(6)], syncedAt: "c2", hasMore: false)),
        ])
        await runInATask(client)
        let calls = await client.calls
        XCTAssertEqual(calls, ["pull"], "no second page, and no push")
        XCTAssertEqual(settings.translationsSyncedAt(profileId: profileId), "c1", "the page was applied whole, so its cursor is right")
    }

    func test_Scenario_cancelledWhileTheLastPageIsApplied_pushesNothing() async {
        await library.save(record(1))
        library.readWriteGapHook = { [weak library] in library?.readWriteGapHook = nil; cancelTheRunningTask() }
        let client = FakeTranslationSyncClient(pages: [.success(TranslationsDeltaResponse(items: [record(5)], syncedAt: "c1", hasMore: false))])
        await runInATask(client)
        let calls = await client.calls
        XCTAssertEqual(calls, ["pull"], "the step is cancelled before its first batch")
        let pending = await library.pending(binding: profileId)
        XCTAssertEqual(pending.count, 1)
    }

    func test_Scenario_cancelledDuringThePush_marksNothingPushed_andReadsNothingBack() async {
        await library.save(record(1))
        let client = FakeTranslationSyncClient(pushReplies: [.success(TranslationsPushResponse(synced: 0, stale: 1))])
        await client.setWhileAnswering { name in if name == "push" { cancelTheRunningTask() } }
        await runInATask(client)
        let calls = await client.calls
        XCTAssertEqual(calls, ["pull", "push"])
        let pending = await library.pending(binding: profileId)
        XCTAssertEqual(pending.count, 1, "the reply is applied next cycle: the record is still dirty")
    }

    func test_Scenario_cancelledAfterA413_onALoneRecord_doesNotMarkItTooLarge() async {
        await library.save(record(1))
        let client = FakeTranslationSyncClient(pushReplies: [.failure(YourPodsProError.httpError(413))])
        await client.setWhileAnswering { name in if name == "push" { cancelTheRunningTask() } }
        await runInATask(client)
        let pending = await library.pending(binding: profileId)
        XCTAssertEqual(pending.count, 1, "a verdict reached while cancelled is not written")
        let second = FakeTranslationSyncClient()
        await run(second)
        let pushed = await second.pushed
        XCTAssertEqual(pushed.map(\.count), [1], "so the record is still sent next cycle")
    }

    func test_Scenario_cancelledBetweenTheSinglesOfASplitBatch_sendsNoMore() async {
        await library.save(record(1, at: "2026-10-16T18:00:01.000Z")); await library.save(record(2, at: "2026-10-16T18:00:02.000Z"))
        library.readWriteGapHook = { [weak library] in library?.readWriteGapHook = nil; cancelTheRunningTask() }   // in markPushed of the first single
        let client = FakeTranslationSyncClient(pushReplies: [.failure(YourPodsProError.httpError(413)), .success(TranslationsPushResponse(synced: 1))])
        await runInATask(client)
        let pushed = await client.pushed
        XCTAssertEqual(pushed.map(\.count), [2, 1], "the second single is not sent")
        let pending = await library.pending(binding: profileId)
        XCTAssertEqual(pending.map(\.record.guid), ["ep-2"])
    }

    func test_Scenario_cancelledWhileTheBatchIsSettled_readsNothingBack() async {
        await library.save(record(1))
        library.readWriteGapHook = { [weak library] in library?.readWriteGapHook = nil; cancelTheRunningTask() }   // in markPushed
        let client = FakeTranslationSyncClient(pushReplies: [.success(TranslationsPushResponse(synced: 0, stale: 1))])
        await runInATask(client)
        let calls = await client.calls
        XCTAssertEqual(calls, ["pull", "push"], "no by-episode read once cancelled")
        let pending = await library.pending(binding: profileId)
        XCTAssertEqual(pending, [], "the batch was settled before the cancellation was seen")
    }

    func test_Scenario_cancelledBetweenTwoEpisodeReads_readsNoMore() async {
        await library.save(record(1, at: "2026-10-16T18:00:01.000Z")); await library.save(record(2, at: "2026-10-16T18:00:02.000Z"))
        let client = FakeTranslationSyncClient(pushReplies: [.success(TranslationsPushResponse(synced: 0, stale: 2))])
        library.readWriteGapHook = { [weak library] in
            if await client.calls.contains("episode") { library?.readWriteGapHook = nil; cancelTheRunningTask() }   // adopting the first answer
        }
        await runInATask(client)
        let queries = await client.episodeQueries
        XCTAssertEqual(queries.count, 1, "the second episode is not read")
    }

    func test_Scenario_cancelledDuringTheEpisodeRead_adoptsNothing() async {
        await library.save(record(1))
        var theirs = record(1, at: "2026-10-16T19:00:00.000Z"); theirs.text = TranslationText(title: "Theirs")
        let client = FakeTranslationSyncClient(pushReplies: [.success(TranslationsPushResponse(synced: 0, stale: 1))], byEpisode: [theirs])
        await client.setWhileAnswering { name in if name == "episode" { cancelTheRunningTask() } }
        await runInATask(client)
        let title = await titleOnDisk(ofEpisode: 1)
        XCTAssertEqual(title, "Titel 1", "the server's copy is adopted by the next pull instead")
    }

    func test_Scenario_aProfileChangeDuringThePull_appliesNothing_storesNoCursor_andPushesNothing() async {
        await library.save(record(1))
        let client = FakeTranslationSyncClient(pages: [.success(TranslationsDeltaResponse(items: [record(5)], syncedAt: "c1", hasMore: false))])
        await client.setWhileAnswering { name in if name == "pull" { switchAwayFromTheProfile() } }
        await run(client)
        let calls = await client.calls
        XCTAssertEqual(calls, ["pull"])
        XCTAssertNil(settings.translationsSyncedAt(profileId: profileId))
        let fifth = await titleOnDisk(ofEpisode: 5)
        XCTAssertNil(fifth, "a record for a profile that is no longer active is not written")
    }

    func test_Scenario_aProfileChangeWhileAPageIsApplied_storesNoCursor_andPagesNoFurther() async {
        await library.save(record(1))
        library.readWriteGapHook = { [weak library] in library?.readWriteGapHook = nil; switchAwayFromTheProfile() }
        let client = FakeTranslationSyncClient(pages: [
            .success(TranslationsDeltaResponse(items: [record(5)], syncedAt: "c1", hasMore: true)),
            .success(TranslationsDeltaResponse(items: [record(6)], syncedAt: "c2", hasMore: false)),
        ])
        await run(client)
        let calls = await client.calls
        XCTAssertEqual(calls, ["pull"])
        XCTAssertNil(settings.translationsSyncedAt(profileId: profileId),
                     "clearProfileData forgets the cursor with the profile: a write after it would outlive the profile")
    }

    func test_Scenario_aProfileChangeDuringThePush_marksNothingPushed() async {
        await library.save(record(1))
        let client = FakeTranslationSyncClient(pushReplies: [.success(TranslationsPushResponse(synced: 1))])
        await client.setWhileAnswering { name in if name == "push" { switchAwayFromTheProfile() } }
        await run(client)
        let pending = await library.pending(binding: profileId)
        XCTAssertEqual(pending.count, 1, "the reply belongs to a profile that is gone: it is not settled")
    }

    func test_Scenario_aProfileChangeDuringTheEpisodeRead_adoptsNothing() async {
        await library.save(record(1))
        var theirs = record(1, at: "2026-10-16T19:00:00.000Z"); theirs.text = TranslationText(title: "Theirs")
        let client = FakeTranslationSyncClient(pushReplies: [.success(TranslationsPushResponse(synced: 0, stale: 1))], byEpisode: [theirs])
        await client.setWhileAnswering { name in if name == "episode" { switchAwayFromTheProfile() } }
        await run(client)
        let title = await titleOnDisk(ofEpisode: 1)
        XCTAssertEqual(title, "Titel 1")
    }

    /// Every `adoptServerCopies` is a library write, so each one re-checks before it runs, not once per group.
    /// Two languages of one episode are one group; the profile changes while the first is adopted, and the second is left alone.
    func test_Scenario_aProfileChangeBetweenTwoAdoptions_adoptsNoFurtherCopy() async {
        await library.save(record(1, lang: "nl", at: "2026-10-16T18:00:01.000Z")); await library.save(record(1, lang: "de", at: "2026-10-16T18:00:02.000Z"))
        var theirsNl = record(1, lang: "nl", at: "2026-10-16T19:00:00.000Z"); theirsNl.text = TranslationText(title: "Theirs nl")
        var theirsDe = record(1, lang: "de", at: "2026-10-16T19:00:00.000Z"); theirsDe.text = TranslationText(title: "Theirs de")
        let client = FakeTranslationSyncClient(pushReplies: [.success(TranslationsPushResponse(synced: 0, stale: 2))], byEpisode: [theirsNl, theirsDe])
        library.readWriteGapHook = { [weak library] in
            if await client.calls.contains("episode") { library?.readWriteGapHook = nil; switchAwayFromTheProfile() }   // while the first copy is adopted
        }
        await run(client)
        let queries = await client.episodeQueries
        XCTAssertEqual(queries.count, 1, "precondition: the two languages are one group and one read")
        let stored = await storedOnDisk()
        XCTAssertEqual(stored.first { $0.record.lang == "nl" }?.record.text?.title, "Theirs nl", "the adoption under way finishes")
        XCTAssertEqual(stored.first { $0.record.lang == "de" }?.record.text?.title, "Titel 1", "and the next one does not start")
    }

    /// The cancellation half of the same check.
    func test_Scenario_cancelledBetweenTwoAdoptions_adoptsNoFurtherCopy() async {
        await library.save(record(1, lang: "nl", at: "2026-10-16T18:00:01.000Z")); await library.save(record(1, lang: "de", at: "2026-10-16T18:00:02.000Z"))
        var theirsNl = record(1, lang: "nl", at: "2026-10-16T19:00:00.000Z"); theirsNl.text = TranslationText(title: "Theirs nl")
        var theirsDe = record(1, lang: "de", at: "2026-10-16T19:00:00.000Z"); theirsDe.text = TranslationText(title: "Theirs de")
        let client = FakeTranslationSyncClient(pushReplies: [.success(TranslationsPushResponse(synced: 0, stale: 2))], byEpisode: [theirsNl, theirsDe])
        library.readWriteGapHook = { [weak library] in
            if await client.calls.contains("episode") { library?.readWriteGapHook = nil; cancelTheRunningTask() }
        }
        await runInATask(client)
        let stored = await storedOnDisk()
        XCTAssertEqual(stored.first { $0.record.lang == "nl" }?.record.text?.title, "Theirs nl")
        XCTAssertEqual(stored.first { $0.record.lang == "de" }?.record.text?.title, "Titel 1")
    }

    /// A by-episode row the lenient decoder skipped is not an absent one. "No copy in the answer" reads as "the
    /// server holds a newer delete" and forgets the local record, so with a skipped row a record is adopted only when its own
    /// copy came through, and the others are left as they are.
    func test_push_stale_aSkippedServerRow_doesNotMakeTheLocalRecordLookDeleted() async {
        await library.save(record(1))
        let client = FakeTranslationSyncClient(pushReplies: [.success(TranslationsPushResponse(synced: 0, stale: 1))], byEpisode: [], byEpisodeSkipped: 1)
        await run(client)
        let title = await titleOnDisk(ofEpisode: 1)
        XCTAssertEqual(title, "Titel 1", "the answer lost a row it could not decode: the record survives")
    }

    func test_push_stale_aSkippedServerRow_stillAdoptsTheCopiesThatCameThrough() async {
        await library.save(record(1, lang: "nl", at: "2026-10-16T18:00:01.000Z")); await library.save(record(1, lang: "de", at: "2026-10-16T18:00:02.000Z"))
        var theirsNl = record(1, lang: "nl", at: "2026-10-16T19:00:00.000Z"); theirsNl.text = TranslationText(title: "Theirs nl")
        let client = FakeTranslationSyncClient(pushReplies: [.success(TranslationsPushResponse(synced: 0, stale: 2))], byEpisode: [theirsNl], byEpisodeSkipped: 1)
        await run(client)
        let stored = await storedOnDisk()
        XCTAssertEqual(stored.first { $0.record.lang == "nl" }?.record.text?.title, "Theirs nl", "its copy came through")
        XCTAssertEqual(stored.first { $0.record.lang == "de" }?.record.text?.title, "Titel 1", "its copy may be the row that did not")
    }

    /// Without a skipped row the same answer does mean "newer delete": the record is forgotten (the control for the two above).
    func test_push_stale_anAnswerWithoutTheRecord_andNothingSkipped_forgetsIt() async {
        await library.save(record(1))
        let client = FakeTranslationSyncClient(pushReplies: [.success(TranslationsPushResponse(synced: 0, stale: 1))])
        await run(client)
        let title = await titleOnDisk(ofEpisode: 1)
        XCTAssertNil(title, "the server holds a newer delete")
    }

    // MARK: A client without the translation routes, an unencodable record, a 402 for another profile

    /// The `TranslationSyncCapable` gate. `FakeAnnotationSyncClient` is a `SyncClient` that has no translation
    /// routes: the step must neither crash nor touch the records or the cursor.
    func test_step_doesNothing_withAClientThatHasNoTranslationRoutes() async {
        await library.save(record(1))
        settings.setTranslationsSyncedAt("before", profileId: profileId)
        let incapable = FakeAnnotationSyncClient(response: AnnotationSyncResponse(synced: 0, dropped: 0, annotations: [], syncedAt: nil))
        await ProSyncOrchestrator(client: incapable).syncTranslations(library: library, settingsManager: settings, bindingAtStart: profileId)
        let pending = await library.pending(binding: profileId)
        XCTAssertEqual(pending.count, 1)
        XCTAssertEqual(settings.translationsSyncedAt(profileId: profileId), "before")
    }

    /// A record whose push body cannot be encoded would fail every batch it sits in, and `pending` puts the oldest
    /// first, so it would starve the profile's whole push. It is left out of the batches and settled on this device with the code
    /// `unencodable`, so it stays unsendable until it changes. (The store's own encoder refuses a non-finite number too, so no
    /// record like this is saved today; the sizing function is injected to make one.)
    func test_Scenario_anUnencodableRecord_isSettledLocally_andTheGoodOneStillGoesUp() async {
        await library.save(record(1, at: "2026-10-16T18:00:01.000Z")); await library.save(record(2, at: "2026-10-16T18:00:02.000Z"))
        let client = FakeTranslationSyncClient()
        let encodable: (TranslationRecord) -> Int? = { record in record.guid == "ep-1" ? nil : 1_000 }
        await ProSyncOrchestrator(client: client).syncTranslations(library: library, settingsManager: settings, bindingAtStart: profileId, recordSize: encodable)
        let pushed = await client.pushed
        XCTAssertEqual(pushed.map { $0.map(\.guid) }, [["ep-2"]], "only the good record is sent")
        let stored = await storedOnDisk()
        let bad = stored.first { $0.record.guid == "ep-1" }
        XCTAssertEqual(bad?.dropCode, "unencodable"); XCTAssertEqual(bad?.dirty, false)
        let pending = await library.pending(binding: profileId)
        XCTAssertEqual(pending, [], "and neither is waiting")
        let second = FakeTranslationSyncClient()
        await ProSyncOrchestrator(client: second).syncTranslations(library: library, settingsManager: settings, bindingAtStart: profileId, recordSize: encodable)
        let calls = await second.calls
        XCTAssertEqual(calls, ["pull"], "the unencodable record is not tried again unchanged")
    }

    func test_translationPushPlan_leavesARecordItCannotEncodeOutOfEveryBatch_andNeverSizesItAsZero() {
        var bad = record(1); bad.text = TranslationText(chapters: [TranslatedChapter(startSec: .infinity, title: "x")])
        let good = record(2)
        let items = [bad, good].map { StoredTranslation(record: $0, binding: "p", dirty: true) }
        let plan = ProSyncOrchestrator.translationPushPlan(items)
        XCTAssertEqual(plan.batches.map { $0.map(\.record.guid) }, [["ep-2"]])
        XCTAssertEqual(plan.unencodable.map(\.record.guid), ["ep-1"])
        XCTAssertEqual(ProSyncOrchestrator.translationBatches(items).map(\.count), [1], "the batches the brief names leave it out too")
    }

    /// A 402 belongs to the account whose request got it. If the profile changed meanwhile, filing it as the
    /// verdict would mark the new account free.
    func test_pull402_afterTheProfileChanged_recordsNoVerdict() async {
        let client = FakeTranslationSyncClient(pages: [.failure(YourPodsProError.subscriptionRequired(nil))])
        await client.setWhileAnswering { name in if name == "pull" { switchAwayFromTheProfile() } }
        await run(client)
        XCTAssertNil(UserDefaults.standard.object(forKey: SettingsManager.proServerVerdictKey), "no verdict was recorded")
    }

    func test_push402_afterTheProfileChanged_recordsNoVerdict_andLeavesTheRecordWaiting() async {
        await library.save(record(1))
        let client = FakeTranslationSyncClient(pushReplies: [.failure(YourPodsProError.subscriptionRequired(nil))])
        await client.setWhileAnswering { name in if name == "push" { switchAwayFromTheProfile() } }
        await run(client)
        XCTAssertNil(UserDefaults.standard.object(forKey: SettingsManager.proServerVerdictKey), "no verdict was recorded")
        let pending = await library.pending(binding: profileId)
        XCTAssertEqual(pending.count, 1)
    }

    // MARK: Batches and cleanup

    func test_translationBatches_respectTheItemCapAndTheBodyBudget_andAnOversizeRecordGoesAlone() {
        XCTAssertEqual(ProSyncOrchestrator.translationPushBatch, 20, "maxSyncTranslations")
        XCTAssertEqual(ProSyncOrchestrator.translationPushBodyBudget, 900 * 1024, "under the 1 MiB body cap")
        var big = record(99); big.text = TranslationText(descriptionHtml: String(repeating: "x", count: ProSyncOrchestrator.translationPushBodyBudget + 1))
        let items = (0..<21).map { StoredTranslation(record: record($0), binding: "p", dirty: true) } + [StoredTranslation(record: big, binding: "p", dirty: true)]
        let batches = ProSyncOrchestrator.translationBatches(items)
        XCTAssertEqual(batches.map(\.count), [20, 1, 1]); XCTAssertEqual(batches.last?.first?.record.guid, "ep-99")
    }

    /// Never-pushed translations are never deleted by a profile change.
    func test_clearProfileData_forgetsTheCursorAndThePushedRecords_andKeepsTheNeverPushedOnesAsLocal() async throws {
        let container = try ModelContainer(for: Podcast.self, Episode.self, Annotation.self, configurations: ModelConfiguration(isStoredInMemoryOnly: true))
        let manager = PodcastManager(modelContext: container.mainContext)
        manager.translations = library
        await library.save(record(1))
        await run(FakeTranslationSyncClient())                                 // record 1 goes up
        await library.save(record(2))                                          // record 2 never does
        settings.setTranslationsSyncedAt("c", profileId: profileId)
        await manager.clearProfileData(profileId: profileId)?.value
        XCTAssertNil(UserDefaults.standard.string(forKey: SettingsManager.translationsCursorKey(profileId: profileId)))
        let left = await library.pending(binding: profileId)
        XCTAssertEqual(left, [])
        settings.activeProfileId = nil                                         // Vault
        let refs = try (1...2).map { try episodeRef($0) }
        let pushed = await library.record(for: refs[0], kind: .translation, lang: "nl")
        let neverPushed = await library.record(for: refs[1], kind: .translation, lang: "nl")
        XCTAssertNil(pushed, "the server holds it")
        XCTAssertEqual(neverPushed?.record.guid, "ep-2"); XCTAssertNil(neverPushed?.binding); XCTAssertEqual(neverPushed?.dirty, false)
    }

    /// After `POST /account/delete` the server holds nothing, so every record stays local.
    func test_accountDeletion_keepsEveryTranslation_asLocal() async throws {
        let container = try ModelContainer(for: Podcast.self, Episode.self, Annotation.self, configurations: ModelConfiguration(isStoredInMemoryOnly: true))
        let manager = PodcastManager(modelContext: container.mainContext)
        manager.translations = library
        await library.save(record(1))
        await run(FakeTranslationSyncClient())                                 // record 1 goes up
        await library.save(record(2))                                          // record 2 never does
        await manager.clearProfileData(profileId: profileId, keepingPushedTranslations: true)?.value
        settings.activeProfileId = nil                                         // Vault
        let refs = try (1...2).map { try episodeRef($0) }
        for (episode, guid) in zip(refs, ["ep-1", "ep-2"]) {
            let kept = await library.record(for: episode, kind: .translation, lang: "nl")
            XCTAssertEqual(kept?.record.guid, guid, "\(guid): pushed or not, it now exists only on this device")
            XCTAssertNil(kept?.binding, guid); XCTAssertEqual(kept?.dirty, false, guid)
        }
        let bound = await library.pending(binding: profileId)
        XCTAssertEqual(bound, [])
    }

    /// The view routes every profile removal through one awaited publication boundary. Only a
    /// server-confirmed account deletion retains pushed translations; runtime tests above pin the
    /// translation effects and AccountProfileCleanupTests pin failure/retry and phase ordering.
    func test_theAccountDeletionAlone_keepsThePushedTranslations_afterTheServerConfirms() throws {
        let text = try source("YourPods/YourPods/Views/ProfileSelectionView.swift")
        func section(_ start: String, _ end: String) throws -> String {
            let tail = try XCTUnwrap(text.components(separatedBy: start).dropFirst().first, start)
            let boundary = try XCTUnwrap(tail.range(of: end), end)
            return String(tail[..<boundary.lowerBound])
        }
        func position(_ needle: String, in section: String) throws -> String.Index {
            try XCTUnwrap(section.range(of: needle)?.lowerBound, needle)
        }

        let password = try section("ChangePasswordView(profile: profile) {", ".environment(subscriptionManager)")
        XCTAssertTrue(password.contains("try await onRemove(profile.id, false)"))
        XCTAssertLessThan(try position("try await onRemove(profile.id, false)", in: password),
                          try position("dismiss()", in: password))
        let profileDelete = try section("private func deleteProfile() async {", "/// Server-first account deletion")
        XCTAssertTrue(profileDelete.contains("try await onRemove(profile.id, false)"))
        XCTAssertLessThan(try position("try await onRemove(profile.id, false)", in: profileDelete),
                          try position("dismiss()", in: profileDelete))

        let account = try section("private func performAccountDeletion() async {", "/// GDPR:")
        let remote = try position("try await accountCleanup.performRemote {", in: account)
        let server = try position("try await proClient.deleteAccount(reason:", in: account)
        let local = try position("try await accountCleanup.finishLocal {", in: account)
        let keep = try position("try await onRemove(profile.id, true)", in: account)
        let dismiss = try position("dismiss()", in: account)
        XCTAssertTrue(account.contains("try await accountCleanup.performRemote {\n                    try await proClient.deleteAccount(reason:"))
        XCTAssertTrue(account.contains("try await accountCleanup.finishLocal {\n                try await onRemove(profile.id, true)\n            }"))
        XCTAssertLessThan(remote, server)
        XCTAssertLessThan(server, local)
        XCTAssertLessThan(local, keep)
        XCTAssertLessThan(keep, dismiss)
        XCTAssertTrue(account.contains("if !accountCleanup.needsLocalCleanup"), "retry skips a confirmed remote deletion")
        XCTAssertTrue(account.contains("} catch {"), "failed phases must not dismiss as success")
        XCTAssertEqual(text.components(separatedBy: "try await onRemove(profile.id,").count - 1, 3,
                       "all removal callback callers must be classified")
        XCTAssertEqual(text.components(separatedBy: "try await onRemove(profile.id, true)").count - 1, 1,
                       "only the confirmed-account cleanup requests retention")

        // The callback is no longer the last argument (`isUltraOnly:` and `popRequest:` follow it), so it ends at its "},".
        let callback = try section("onRemove: { id, keepTranslations in", "},\n")
        XCTAssertTrue(callback.contains("try await removeProfiles([id], keepingPushedTranslations: keepTranslations)"))
        let listDelete = try section("private func deleteProfiles(at indexSet: IndexSet)", "/// All delete surfaces")
        XCTAssertTrue(listDelete.contains("try await removeProfiles(ids)"))
        let removal = try section("private func removeProfiles(_ ids: [String], keepingPushedTranslations: Bool = false)", "private func loadProfiles()")
        let publication = try position("try await podcastManager.withDiscoveryBindingPublication(", in: removal)
        let clear = try position("podcastManager.clearProfileData(profileId: profile.id, keepingPushedTranslations: keepingPushedTranslations)", in: removal)
        let persist = try position("UserDefaults.standard.set(encoded, forKey: \"serverProfiles\")", in: removal)
        XCTAssertLessThan(publication, clear)
        XCTAssertLessThan(clear, persist)
    }

}

// MARK: - Test Support

/// Counts the library's read-write gaps, so a hook can act on the nth.
@MainActor
private final class GapCounter { var count = 0 }

/// A client that answers the three translation routes from a script. Like `FakeAnnotationSyncClient` it does **not** fail on a
/// cancelled task, so the step reaches its gates with a reply in hand, which is the state the gates exist for.
actor FakeTranslationSyncClient: SyncClient, TranslationSyncCapable {
    var supportsQueueSync: Bool { false }
    var supportsSettingsSync: Bool { false }

    private var pages: [Result<TranslationsDeltaResponse, Error>]
    private var pushReplies: [Result<TranslationsPushResponse, Error>]
    private let byEpisode: [TranslationRecord]
    private let byEpisodeSkipped: Int
    private var whileAnswering: (@Sendable (String) -> Void)?

    /// `"pull"`, `"episode"` and `"push"`, in call order.
    private(set) var calls: [String] = []
    private(set) var pulledSince: [String?] = []
    private(set) var pushed: [[TranslationRecord]] = []
    /// Each by-episode read as `feedUrl|guid|enclosureUrl` (`-` for none).
    private(set) var episodeQueries: [String] = []

    /// `byEpisodeSkipped` is how many rows of the by-episode answer the lenient decoder left out.
    init(pages: [Result<TranslationsDeltaResponse, Error>] = [], pushReplies: [Result<TranslationsPushResponse, Error>] = [],
         byEpisode: [TranslationRecord] = [], byEpisodeSkipped: Int = 0) {
        self.pages = pages
        self.pushReplies = pushReplies
        self.byEpisode = byEpisode
        self.byEpisodeSkipped = byEpisodeSkipped
    }

    /// Runs inside every call with its name (`"pull"`, `"episode"`, `"push"`), after the call is recorded and before it answers:
    /// a test's way to cancel the step or change the active profile while the step awaits the reply.
    func setWhileAnswering(_ hook: (@Sendable (String) -> Void)?) { whileAnswering = hook }

    func pullTranslations(since: String?) async throws -> TranslationsDeltaResponse {
        calls.append("pull"); pulledSince.append(since)
        whileAnswering?("pull")
        guard !pages.isEmpty else { return TranslationsDeltaResponse(items: [], syncedAt: since, hasMore: false) }
        return try pages.removeFirst().get()
    }

    func episodeTranslations(feedUrl: String, guid: String?, enclosureUrl: String?) async throws -> TranslationItemList {
        calls.append("episode"); episodeQueries.append("\(feedUrl)|\(guid ?? "-")|\(enclosureUrl ?? "-")")
        whileAnswering?("episode")
        return TranslationItemList(items: byEpisode, skipped: byEpisodeSkipped)
    }

    func pushTranslations(_ items: [TranslationRecord]) async throws -> TranslationsPushResponse {
        calls.append("push"); pushed.append(items)
        whileAnswering?("push")
        guard !pushReplies.isEmpty else { return TranslationsPushResponse(synced: items.count) }
        return try pushReplies.removeFirst().get()
    }

    func pushSubscriptions(add: [String], remove: [String], deviceId: String) async throws -> [URLRewrite] { [] }
    func pullSubscriptionChanges(deviceId: String, since: Int) async throws -> SubscriptionDelta {
        SubscriptionDelta(add: [], remove: [], timestamp: 0)
    }
    func uploadEpisodeActions(_ actions: [EpisodeAction]) async throws -> [URLRewrite] { [] }
    func getEpisodeActions(since: Int) async throws -> [EpisodeAction] { [] }
    func syncQueue(items: [QueueSyncItem]) async throws -> QueueSyncResult { QueueSyncResult(items: [], droppedItems: []) }
    func getQueue() async throws -> [QueueSyncItem] { [] }
}
