import XCTest
import SwiftData
@testable import YourPods

/// Undoing "Mark All as Played" restored each episode's position locally, then sent `POST /playback/uncomplete` for every
/// restored episode that had not been played before, the half-listened ones included. That endpoint sets `position_sec = 0`
/// and bumps `updated_at`, so the next `GET /playback/recent` handed the zero to every device, the originating one too: the
/// six episodes the user had been listening to read 0:00 everywhere (gap5-4).
///
/// The server's behaviour: a versionless `syncPlayback` with `completed: false` does NOT un-complete (the
/// merge is sticky-true), so for each episode the bulk action completed:
///  (a) `POST /playback/uncomplete`, stamped at undo time. It sets completed = false and position 0, and its event-time guard
///      accepts it because it is newer than the mark-played;
///  (b) only for an episode that was part-listened: its prior position, stamped strictly AFTER (a), so event-time-wins lands it;
///  an episode that was at 0 needs only (a).
@MainActor
final class UndoMarkAllPlayedTests: XCTestCase {

    private actor UndoSpy: SyncClient {
        var supportsQueueSync: Bool { false }
        var supportsSettingsSync: Bool { false }

        enum Call: Equatable {
            case uncomplete(url: String, stamp: Date?)
            case position(url: String, positionSec: Double?, completed: Bool?, stamp: Date?)
            case upload(actions: [EpisodeAction])
            static func == (lhs: Call, rhs: Call) -> Bool {
                switch (lhs, rhs) {
                case let (.uncomplete(a, s), .uncomplete(b, t)): return a == b && s == t
                case let (.position(a, p, c, s), .position(b, q, d, t)): return a == b && p == q && c == d && s == t
                case let (.upload(a), .upload(b)): return a.map(\.episode) == b.map(\.episode)
                default: return false
                }
            }
        }
        private(set) var calls: [Call] = []
        /// What each `syncPlayback` said about its episode (S10a), by episode URL; the last one wins.
        private(set) var rowMetadataByUrl: [String: PlaybackRowMetadata] = [:]
        private var uncompleteFailures: [String: Error] = [:]
        /// When set, every upload and every syncPlayback throws it (the device is offline).
        private var uploadFailure: Error?
        private(set) var uncompleteAttempts: [String] = []

        /// Every request in the order it started and ended: "upload:start", "upload:end", "playback:<url>:start",
        /// "playback:<url>:end", "uncomplete:<url>". The ordering the server's rules are about.
        private(set) var events: [String] = []

        /// Parks the next upload / syncPlayback until released (a request in flight when the user taps Undo).
        private var parkUploads = false
        private var parkPlaybacks = false
        private var uploadGate: CheckedContinuation<Error?, Never>?
        private var playbackGate: CheckedContinuation<Error?, Never>?
        private(set) var uploadParked = false
        private(set) var playbackParked = false
        private var playbackFailure: Error?
        /// The unhide requests received, in order.
        private(set) var unhides: [[String]] = []
        /// An upload carrying an action for one of these episode URLs throws the paired error.
        private var uploadFailuresFor: [String: Error] = [:]
        private(set) var uploadAttempts = 0
        func failUpload(containing url: String, with error: Error) { uploadFailuresFor[url] = error }
        func unhideEpisodes(_ episodeUrls: [String]) async throws { unhides.append(episodeUrls) }

        func failUncomplete(for url: String, with error: Error) { uncompleteFailures[url] = error }
        func clearUncompleteFailures() { uncompleteFailures = [:] }
        /// Runs just before an uncomplete is answered: lets a test look at the app's state at that moment.
        private var beforeUncomplete: (@Sendable (String) async -> Void)?
        func setBeforeUncomplete(_ hook: (@Sendable (String) async -> Void)?) { beforeUncomplete = hook }
        func setUploadFailure(_ error: Error?) { uploadFailure = error }
        func setPlaybackFailure(_ error: Error?) { playbackFailure = error }
        func setParkUploads(_ value: Bool) { parkUploads = value }
        func setParkPlaybacks(_ value: Bool) { parkPlaybacks = value }
        func releaseUpload(error: Error? = nil) { uploadGate?.resume(returning: error); uploadGate = nil }
        func releasePlayback(error: Error? = nil) { playbackGate?.resume(returning: error); playbackGate = nil }
        func reset() { calls = []; uncompleteAttempts = []; events = [] }

        func uncompletePlayback(podcastUrl: String, episodeUrl: String, episodeGuid: String?, clientUpdatedAt: Date?) async throws {
            uncompleteAttempts.append(episodeUrl)
            events.append("uncomplete:\(episodeUrl)")
            await beforeUncomplete?(episodeUrl)
            if let failure = uncompleteFailures[episodeUrl] { throw failure }
            calls.append(.uncomplete(url: episodeUrl, stamp: clientUpdatedAt))
        }

        func syncPlayback(
            podcastUrl: String, episodeUrl: String, episodeGuid: String?, positionSec: Double?, durationSec: Double?,
            nowPlaying: Bool?, completed: Bool?, deviceId: String?, clientUpdatedAt: Date?, baseVersion: Int64?,
            metadata: PlaybackRowMetadata?
        ) async throws -> ProPlaybackSyncResponse? {
            events.append("playback:\(episodeUrl):\(completed == true ? "completed" : "other"):start")
            if parkPlaybacks {
                playbackParked = true
                let released = await withCheckedContinuation { (gate: CheckedContinuation<Error?, Never>) in playbackGate = gate }
                playbackParked = false
                if let released { events.append("playback:\(episodeUrl):end"); throw released }
            }
            events.append("playback:\(episodeUrl):end")
            if let uploadFailure { throw uploadFailure }
            if let playbackFailure { throw playbackFailure }
            calls.append(.position(url: episodeUrl, positionSec: positionSec, completed: completed, stamp: clientUpdatedAt))
            if let metadata { rowMetadataByUrl[episodeUrl] = metadata }
            return nil
        }

        func uploadEpisodeActions(_ actions: [EpisodeAction]) async throws -> [URLRewrite] {
            uploadAttempts += 1
            if let failure = actions.compactMap({ uploadFailuresFor[$0.episode] }).first { throw failure }
            events.append("upload:start:\(actions.map { "\($0.guid ?? "?")=\($0.position ?? -1)" }.joined(separator: ","))")
            if parkUploads {
                uploadParked = true
                let released = await withCheckedContinuation { (gate: CheckedContinuation<Error?, Never>) in uploadGate = gate }
                uploadParked = false
                if let released { events.append("upload:end"); throw released }
            }
            events.append("upload:end")
            if let uploadFailure { throw uploadFailure }
            calls.append(.upload(actions: actions))
            return []
        }

        func pushSubscriptions(add: [String], remove: [String], deviceId: String) async throws -> [URLRewrite] { [] }
        func pullSubscriptionChanges(deviceId: String, since: Int) async throws -> SubscriptionDelta {
            SubscriptionDelta(add: [], remove: [], timestamp: 0)
        }
        func getEpisodeActions(since: Int) async throws -> [EpisodeAction] { [] }
        func syncQueue(items: [QueueSyncItem]) async throws -> QueueSyncResult { QueueSyncResult(items: [], droppedItems: []) }
        func getQueue() async throws -> [QueueSyncItem] { [] }
    }

    private var container: ModelContainer!
    private var context: ModelContext!
    private var manager: PodcastManager!
    private var podcast: Podcast!
    private let profileId = "undo-bulk-profile"
    private let feedUrl = "https://example.com/undo-feed.xml"

    private func url(_ n: Int) -> String { "https://example.com/undo-\(n).mp3" }

    override func setUp() async throws {
        try await super.setUp()
        UserDefaults.standard.set(profileId, forKey: "activeProfileId")
        container = try ModelContainer(for: Podcast.self, Episode.self,
                                       configurations: ModelConfiguration(isStoredInMemoryOnly: true))
        context = container.mainContext
        UserDefaults.standard.removeObject(forKey: "pendingUncompletes_\(profileId)")
        manager = PodcastManager(modelContext: context)
        manager.episodeActionSync.uncompleteMinInterval = 0       // the pace is tested with a fake clock; no test waits for it
        useProfile(.yourpodsPro)
    }

    /// Saves one active profile of `type`: completion authority (and so how the undo reaches the server) follows it.
    private func useProfile(_ type: ProfileType) {
        let profile = ServerProfile(id: profileId, name: "Undo \(type.rawValue)", baseUrl: "https://sync.example.com",
                                    username: "user", deviceId: "undo-device", profileType: type)
        UserDefaults.standard.set(try! JSONEncoder().encode([profile]), forKey: "serverProfiles")
        manager.settingsManager = SettingsManager()
    }

    override func tearDown() async throws {
        UserDefaults.standard.removeObject(forKey: "pendingUncompletes_\(profileId)")
        UserDefaults.standard.removeObject(forKey: "serverProfiles")
        UserDefaults.standard.removeObject(forKey: "activeProfileId")
        try? FileManager.default.removeItem(at: EpisodeActionSyncService.completionOutboxFileURL(forProfile: profileId))
        if let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first {
            try? FileManager.default.removeItem(at: appSupport.appendingPathComponent("pendingActionOutbox.json"))
        }
        manager = nil; podcast = nil; context = nil; container = nil
        try await super.tearDown()
    }

    /// E1: never listened. E2: 600 s in. E3: already played before the bulk action (it must stay untouched).
    private func makeShow(episodes count: Int = 3) {
        podcast = Podcast(url: feedUrl, title: "Undo Show")
        context.insert(podcast)
        for n in 1...count {
            let episode = Episode(guid: "undo-\(n)", title: "Episode \(n)", audioUrl: url(n),
                                  pubDate: Date(timeIntervalSince1970: 1_700_000_000 + Double(n)), durationSeconds: 1800, podcast: podcast)
            context.insert(episode)
            if n == 2 || n > 3 { episode.listenedSeconds = 600 }
            if n == 3 { episode.isPlayed = true; episode.listenedSeconds = 1800 }
        }
        try! context.save()
        manager.subscriptions = [podcast]
    }

    private func episode(_ n: Int) -> Episode { podcast.episodes.first { $0.guid == "undo-\(n)" }! }

    /// Runs the bulk action against a working server, so the server knows the completions, then forgets the calls.
    private func markAllPlayedAndDeliver(_ spy: UndoSpy) async -> BulkActionUndo? {
        manager.setSyncClient(spy, deviceId: "undo-device")
        manager.markAllEpisodesAsPlayed(for: podcast)
        await manager.bulkPlayedUploadTask?.value
        await spy.reset()
        return manager.mostRecentBulkAction(for: podcast)
    }

    // MARK: - Two subscribed shows sharing a guid (audit 04.7, with 10.15's scoping)

    /// The undo resolved its guids through a first-wins map over every subscribed show, so with a twin ranked first it
    /// restored the twin's copy and left the show the user undid on marked played.
    func test_undoMarkPlayed_restoresTheEntrysShow_whenAnotherSubscriptionSharesTheGuid() async throws {
        makeShow()
        let twin = Podcast(url: "https://twin.example.com/ad-free", title: "Twin")
        context.insert(twin)
        let twinCopy = Episode(guid: "undo-1", title: "Twin's Episode 1", audioUrl: "https://twin.example.com/1.mp3",
                               durationSeconds: 1800, podcast: twin)
        context.insert(twinCopy)
        twinCopy.listenedSeconds = 900
        try context.save()
        manager.subscriptions = [twin, podcast]            // the twin ranks first in a first-wins map

        manager.markAllEpisodesAsPlayed(for: podcast)
        let entry = try XCTUnwrap(manager.mostRecentBulkAction(for: podcast))
        manager.undoBulkAction(entry)
        await manager.bulkUndoPushTask?.value

        XCTAssertFalse(episode(1).isPlayed, "the show the user undid must get its episode back")
        XCTAssertEqual(twinCopy.listenedSeconds, 900, "the other show's copy of the guid must be left alone")
    }

    // MARK: - Hidden state is not the undo's to push

    /// Mark as Played and Mark as Unplayed never change hidden state, so undoing one pushes no hide or unhide. An unhide
    /// for every episode restored to "not hidden" un-hid, everywhere, an episode another device hid meanwhile, and a big
    /// batch recorded one pending entry per episode.
    func test_undoMarkPlayed_pushesNoHideOrUnhide() async throws {
        defer { UserDefaults.standard.removeObject(forKey: "pendingHiddenPushes_\(profileId)") }
        let marks: [(name: String, mark: (PodcastManager, Podcast) -> Void)] = [
            ("Mark as Played", { $0.markEpisodesAsPlayed($1.episodes, for: $1) }),
            ("Mark as Unplayed", { $0.markEpisodesAsUnplayed($1.episodes, for: $1) }),
        ]
        for (name, mark) in marks {
            makeShow()
            let spy = UndoSpy()
            manager.setSyncClient(spy, deviceId: "undo-device")
            mark(manager, podcast)
            await manager.bulkPlayedUploadTask?.value
            let entry = try XCTUnwrap(manager.mostRecentBulkAction(for: podcast), "\(name): undo entry")
            UserDefaults.standard.removeObject(forKey: "pendingHiddenPushes_\(profileId)")

            manager.undoBulkAction(entry)
            XCTAssertTrue(manager.episodeActionSync.pendingHiddenPushes().isEmpty, "\(name): no hide or unhide is recorded")
            await manager.bulkUndoPushTask?.value
            let unhides = await spy.unhides
            XCTAssertTrue(unhides.isEmpty, "\(name): no unhide request")
        }
    }

    // MARK: - The wire

    func test_undo_uncompletesWhatTheBulkActionCompleted_thenRestoresOnlyThePartListenedPosition_afterIt() async throws {
        makeShow()
        let spy = UndoSpy()
        let delivered = await markAllPlayedAndDeliver(spy)
        let entry = try XCTUnwrap(delivered)
        let before = Date()

        manager.undoBulkAction(entry)
        await manager.bulkUndoPushTask?.value
        let after = Date()

        let calls = await spy.calls
        // (a): one uncomplete per episode the bulk action completed (E1, E2), none for the one already played (E3).
        let uncompletes: [(url: String, stamp: Date)] = calls.compactMap {
            if case let .uncomplete(url, stamp) = $0, let stamp { return (url, stamp) } else { return nil }
        }
        XCTAssertEqual(Set(uncompletes.map(\.url)), [url(1), url(2)])
        let undoStamp = try XCTUnwrap(uncompletes.first?.stamp)
        XCTAssertTrue((before...after).contains(undoStamp), "stamped at undo time")
        XCTAssertEqual(Set(uncompletes.map(\.stamp)).count, 1, "one undo, one stamp")

        // (b): E2's prior position, stamped strictly after (a); E1 (at 0) gets nothing more.
        let uploads = calls.compactMap { call -> [EpisodeAction]? in if case let .upload(actions) = call { return actions } else { return nil } }.flatMap { $0 }
        XCTAssertEqual(uploads.map(\.episode), [url(2)], "only the part-listened episode's position is restored on the server")
        let restored = try XCTUnwrap(uploads.first)
        XCTAssertEqual(restored.position, 600)
        XCTAssertGreaterThan(TimeInterval(restored.timestamp), undoStamp.timeIntervalSince1970,
                             "strictly after the uncomplete, so event-time-wins lands it")

        // Order: both uncompletes before the position.
        let positionIndex = try XCTUnwrap(calls.firstIndex { if case .upload = $0 { return true } else { return false } })
        let lastUncomplete = try XCTUnwrap(calls.lastIndex { if case .uncomplete = $0 { return true } else { return false } })
        XCTAssertGreaterThan(positionIndex, lastUncomplete, "a position stamped after (a) must also ARRIVE after it, or (a) is stale")

        // Never an un-complete by versionless syncPlayback(completed: false): the server's merge is sticky-true.
        let falsePushes = calls.filter { if case let .position(_, _, completed, _) = $0 { return completed == false } else { return false } }
        XCTAssertTrue(falsePushes.isEmpty)
    }

    func test_undo_restoresTheLocalState() async throws {
        makeShow()
        let spy = UndoSpy()
        let delivered = await markAllPlayedAndDeliver(spy)
        let entry = try XCTUnwrap(delivered)
        XCTAssertTrue(episode(1).isPlayed && episode(2).isPlayed, "precondition")

        manager.undoBulkAction(entry)
        await manager.bulkUndoPushTask?.value

        XCTAssertFalse(episode(1).isPlayed)
        XCTAssertEqual(episode(1).listenedSeconds, 0)
        XCTAssertFalse(episode(2).isPlayed)
        XCTAssertEqual(episode(2).listenedSeconds, 600)
        XCTAssertTrue(episode(3).isPlayed, "the episode that was already played stays played")
    }

    /// The bulk action's `play` at the episode's end sits in the action map. Left there, a later Force Push (or an apply) puts
    /// the end back as the position: the map has to hold the restored state.
    func test_undo_replacesTheBulkActionsPlayInTheActionMap() async throws {
        makeShow()
        let spy = UndoSpy()
        let delivered = await markAllPlayedAndDeliver(spy)
        let entry = try XCTUnwrap(delivered)
        let bulkStamp = manager.episodeActionSync.actionMap["undo-2"]?.timestamp ?? 0

        manager.undoBulkAction(entry)
        await manager.bulkUndoPushTask?.value

        let restored = manager.episodeActionSync.actionMap["undo-2"]
        XCTAssertEqual(restored?.position, 600, "the half-listened episode is back where it was in the map")
        XCTAssertGreaterThan(restored?.timestamp ?? 0, bulkStamp)
        XCTAssertEqual(manager.episodeActionSync.actionMap["undo-1"]?.position, 0)
    }

    // MARK: - Failures

    /// (b) is only sent once (a) has landed: a position stamped after a lost uncomplete would make a retry of it stale.
    func test_undo_noPositionIsSentForAnEpisodeWhoseUncompleteFailed() async throws {
        makeShow()
        let spy = UndoSpy()
        let delivered = await markAllPlayedAndDeliver(spy)
        let entry = try XCTUnwrap(delivered)
        await spy.failUncomplete(for: url(2), with: YourPodsProError.connectionFailed(host: "h", reason: "offline"))

        manager.undoBulkAction(entry)
        await manager.bulkUndoPushTask?.value

        let calls = await spy.calls
        let uploads = calls.compactMap { call -> [EpisodeAction]? in if case let .upload(a) = call { return a } else { return nil } }.flatMap { $0 }
        XCTAssertTrue(uploads.isEmpty, "E2's uncomplete failed, so its position is not pushed after it")
    }

    func test_undo_stopsAtTheFirstSystemicFailure() async throws {
        makeShow()
        let spy = UndoSpy()
        let delivered = await markAllPlayedAndDeliver(spy)
        let entry = try XCTUnwrap(delivered)
        await spy.failUncomplete(for: url(1), with: YourPodsProError.rateLimited(retryAfterSec: 60))
        await spy.failUncomplete(for: url(2), with: YourPodsProError.rateLimited(retryAfterSec: 60))

        manager.undoBulkAction(entry)
        await manager.bulkUndoPushTask?.value

        let attempts = await spy.uncompleteAttempts
        XCTAssertEqual(attempts.count, 1, "one 429 ends the loop instead of sending the rest into the same wall")
    }

    // MARK: - Never delivered

    /// The bulk action's plays were still queued (offline): the server never learned of them, so the undo takes them back
    /// out of the queues and sends the server nothing. A late delivery after the undo would complete the episodes again.
    func test_undo_ofPlaysThatNeverLeftTheDevice_cancelsThemAndSendsNothing() async throws {
        makeShow()
        let spy = UndoSpy()
        await spy.setUploadFailure(YourPodsProError.connectionFailed(host: "h", reason: "offline"))
        manager.setSyncClient(spy, deviceId: "undo-device")
        manager.markAllEpisodesAsPlayed(for: podcast)
        await manager.bulkPlayedUploadTask?.value
        let entry = try XCTUnwrap(manager.mostRecentBulkAction(for: podcast))
        XCTAssertEqual(manager.episodeActionSync.completionOutbox.count, 2, "precondition: both completions are still queued")
        await spy.reset()

        manager.undoBulkAction(entry)
        await manager.bulkUndoPushTask?.value

        let calls = await spy.calls
        let attempts = await spy.uncompleteAttempts
        XCTAssertTrue(calls.isEmpty && attempts.isEmpty, "the server never knew; it is told nothing")
        XCTAssertTrue(manager.episodeActionSync.completionOutbox.isEmpty, "the queued completions are cancelled")
        XCTAssertTrue(manager.episodeActionSync.outbox.values.allSatisfy { $0.action.position != 1800 },
                      "and so are the queued end-of-episode positions")
    }

    // MARK: - The undo lands while the bulk delivery is in flight (gap5-4b)

    /// The common case: the Undo tap arrives while the bulk "Mark as Played" flush is on the wire. On the versionless arm an
    /// older play falls to GREATEST(stored, pushed), so a bulk play (position = duration, stamped at the tap) that lands after
    /// (a) or (b) leaves the episode at its end, uncompleted. Per episode: (1) wait for any request in
    /// flight for it to finish, success or failure; (2) cancel every play or completion for it that is not acknowledged,
    /// including one waiting to retry; (3) then (a), then (b).

    private func waitUntil(_ what: String, file: StaticString = #filePath, line: UInt = #line,
                           _ condition: () async -> Bool) async {
        for _ in 0..<20_000 where !(await condition()) { await Task.yield() }
        let reached = await condition()
        XCTAssertTrue(reached, "timed out waiting for \(what)", file: file, line: line)
    }

    private func indexOf(_ prefix: String, in events: [String]) -> Int? { events.firstIndex { $0.hasPrefix(prefix) } }

    func test_undo_doesNotSendTheUncomplete_untilTheFlushInFlightForTheEpisodeHasFinished() async throws {
        makeShow()
        let spy = UndoSpy()
        manager.setSyncClient(spy, deviceId: "undo-device")
        await spy.setParkUploads(true)
        manager.markAllEpisodesAsPlayed(for: podcast)            // the flush starts and parks on the wire
        await waitUntil("the bulk flush to be on the wire") { await spy.uploadParked }
        let entry = try XCTUnwrap(manager.mostRecentBulkAction(for: podcast))

        manager.undoBulkAction(entry)
        for _ in 0..<500 { await Task.yield() }

        let early = await spy.uncompleteAttempts
        XCTAssertTrue(early.isEmpty, "(a) must not overtake a play that is still in flight for the episode")

        await spy.setParkUploads(false)
        await spy.releaseUpload()
        await manager.bulkPlayedUploadTask?.value
        await manager.bulkUndoPushTask?.value

        let events = await spy.events
        let landed = try XCTUnwrap(indexOf("upload:end", in: events), "\(events)")
        let firstUncomplete = try XCTUnwrap(indexOf("uncomplete:", in: events), "(a) is sent once the flush is done: \(events)")
        XCTAssertLessThan(landed, firstUncomplete)
        // The play landed, so the server holds it: both episodes the bulk action touched get (a).
        let uncompleted = events.filter { $0.hasPrefix("uncomplete:") }
        XCTAssertEqual(Set(uncompleted), ["uncomplete:\(url(1))", "uncomplete:\(url(2))"])
        // The completions that had not started are cancelled, never sent after (a).
        XCTAssertFalse(events[firstUncomplete...].contains { $0.contains(":completed:") }, "\(events)")
    }

    /// A completion on the wire (the drain's single syncPlayback) is waited for too.
    func test_undo_doesNotSendTheUncomplete_untilTheCompletionInFlightHasFinished() async throws {
        makeShow()
        let spy = UndoSpy()
        manager.setSyncClient(spy, deviceId: "undo-device")
        await spy.setParkPlaybacks(true)
        manager.markAllEpisodesAsPlayed(for: podcast)            // plays flush, then the drain parks on the first completion
        await waitUntil("a completion to be on the wire") { await spy.playbackParked }
        let entry = try XCTUnwrap(manager.mostRecentBulkAction(for: podcast))

        manager.undoBulkAction(entry)
        for _ in 0..<500 { await Task.yield() }

        let early = await spy.uncompleteAttempts
        XCTAssertTrue(early.isEmpty, "(a) must not overtake a completion that is still in flight")

        await spy.setParkPlaybacks(false)
        await spy.releasePlayback()
        await manager.bulkPlayedUploadTask?.value
        await manager.bulkUndoPushTask?.value

        let events = await spy.events
        let completionEnd = try XCTUnwrap(events.firstIndex { $0.hasPrefix("playback:") && $0.hasSuffix(":end") }, "\(events)")
        let firstUncomplete = try XCTUnwrap(indexOf("uncomplete:", in: events))
        XCTAssertLessThan(completionEnd, firstUncomplete)
        let completionsStarted = events.filter { $0.hasPrefix("playback:") && $0.hasSuffix(":completed:start") }
        XCTAssertEqual(completionsStarted.count, 1, "only the completion that was already on the wire; the rest were cancelled: \(events)")
    }

    /// The request in flight fails with a 5xx: the server may have applied it, so the episode still gets (a); and the entry
    /// that stays queued "to retry" is cancelled, so nothing completes the episode again after (a).
    func test_undo_aPlayInFlightThatFailsWithA5xx_isCancelledNotRetried_andTheEpisodeStillGetsTheUncomplete() async throws {
        makeShow()
        let spy = UndoSpy()
        manager.setSyncClient(spy, deviceId: "undo-device")
        await spy.setParkUploads(true)
        manager.markAllEpisodesAsPlayed(for: podcast)
        await waitUntil("the bulk flush to be on the wire") { await spy.uploadParked }
        let entry = try XCTUnwrap(manager.mostRecentBulkAction(for: podcast))
        manager.undoBulkAction(entry)

        await spy.setParkUploads(false)
        await spy.releaseUpload(error: YourPodsProError.serverError(503))
        await manager.bulkPlayedUploadTask?.value
        await manager.bulkUndoPushTask?.value
        await manager.flushPendingEpisodeActions()                  // the next sync's flush
        await manager.drainCompletionOutbox(using: spy, baselines: nil)

        let events = await spy.events
        XCTAssertNotNil(indexOf("uncomplete:\(url(1))", in: events), "the 503 may have landed: (a) is sent. \(events)")
        XCTAssertNotNil(indexOf("uncomplete:\(url(2))", in: events))
        let firstUncomplete = try XCTUnwrap(indexOf("uncomplete:", in: events))
        // After (a): no end-of-episode play (position 1800) and no completion is ever sent.
        let afterA = Array(events[firstUncomplete...])
        XCTAssertFalse(afterA.contains { $0.contains("=1800") }, "a play waiting to retry was sent after (a): \(afterA)")
        XCTAssertFalse(afterA.contains { $0.contains(":completed:") }, "a completion was sent after (a): \(afterA)")
        XCTAssertTrue(manager.episodeActionSync.completionOutbox.isEmpty)
        XCTAssertTrue(manager.episodeActionSync.outbox.values.allSatisfy { $0.action.position != 1800 })
    }

    /// A 429 definitely applied nothing: with nothing else gone out for the episode, the server is told nothing.
    func test_undo_aPlayInFlightThatIsAnswered429_wentNowhere_soTheServerIsToldNothing() async throws {
        makeShow()
        let spy = UndoSpy()
        manager.setSyncClient(spy, deviceId: "undo-device")
        await spy.setParkUploads(true)
        manager.markAllEpisodesAsPlayed(for: podcast)
        await waitUntil("the bulk flush to be on the wire") { await spy.uploadParked }
        let entry = try XCTUnwrap(manager.mostRecentBulkAction(for: podcast))
        manager.undoBulkAction(entry)

        await spy.setParkUploads(false)
        await spy.releaseUpload(error: YourPodsProError.rateLimited(retryAfterSec: 60))
        await manager.bulkPlayedUploadTask?.value
        await manager.bulkUndoPushTask?.value

        let events = await spy.events
        XCTAssertNil(indexOf("uncomplete:", in: events), "nothing reached the server for these episodes: \(events)")
        XCTAssertTrue(manager.episodeActionSync.completionOutbox.isEmpty)
        XCTAssertTrue(manager.episodeActionSync.outbox.values.allSatisfy { $0.action.position != 1800 })
    }

    /// The play went out and was acknowledged, the completion is still waiting (a 5xx on it): the episode gets (a), and the
    /// waiting completion is cancelled, never sent after it.
    func test_undo_aPlayThatWentOut_withTheCompletionStillPending_getsTheUncomplete_andTheCompletionIsCancelled() async throws {
        makeShow()
        let spy = UndoSpy()
        await spy.setPlaybackFailure(YourPodsProError.serverError(503))
        manager.setSyncClient(spy, deviceId: "undo-device")
        manager.markAllEpisodesAsPlayed(for: podcast)
        await manager.bulkPlayedUploadTask?.value
        XCTAssertFalse(manager.episodeActionSync.completionOutbox.isEmpty, "precondition: the completions wait to retry")
        let entry = try XCTUnwrap(manager.mostRecentBulkAction(for: podcast))
        await spy.reset()
        await spy.setPlaybackFailure(nil)

        manager.undoBulkAction(entry)
        await manager.bulkUndoPushTask?.value
        await manager.drainCompletionOutbox(using: spy, baselines: nil)

        let events = await spy.events
        XCTAssertNotNil(indexOf("uncomplete:\(url(1))", in: events), "the play was acknowledged: (a). \(events)")
        XCTAssertNotNil(indexOf("uncomplete:\(url(2))", in: events))
        XCTAssertFalse(events.contains { $0.contains(":completed:") }, "the waiting completion was sent after (a): \(events)")
        XCTAssertTrue(manager.episodeActionSync.completionOutbox.isEmpty)
    }

    /// Backgrounding cancels sync work: a cancelled wait does not send (a), and leaves nothing queued to complete the
    /// episodes later.
    func test_undo_aCancelledWait_sendsNoUncomplete_andLeavesNothingQueued() async throws {
        makeShow()
        let spy = UndoSpy()
        manager.setSyncClient(spy, deviceId: "undo-device")
        await spy.setParkUploads(true)
        manager.markAllEpisodesAsPlayed(for: podcast)
        await waitUntil("the bulk flush to be on the wire") { await spy.uploadParked }
        let entry = try XCTUnwrap(manager.mostRecentBulkAction(for: podcast))
        manager.undoBulkAction(entry)
        for _ in 0..<200 { await Task.yield() }

        manager.cancelActiveSync()                                  // what backgrounding does
        await manager.bulkUndoPushTask?.value                       // returns without the flush having finished

        let attempts = await spy.uncompleteAttempts
        XCTAssertTrue(attempts.isEmpty, "a cancelled undo sends no uncomplete")
        XCTAssertEqual(manager.episodeActionSync.pendingUncompleteGuids(), ["undo-1", "undo-2"],
                       "but it owes them: the next sync sends the uncompletes, nothing is dropped")
        await spy.setParkUploads(false)
        await spy.releaseUpload(error: YourPodsProError.serverError(503))
        await manager.bulkPlayedUploadTask?.value
        XCTAssertTrue(manager.episodeActionSync.completionOutbox.isEmpty)
        XCTAssertTrue(manager.episodeActionSync.outbox.values.allSatisfy { $0.action.position != 1800 },
                      "a play left queued by the cancelled undo would complete the episodes again")
    }

    // MARK: - Nothing is dropped, and (b) is not deferred (rv-3)

    /// One transient 500 on one episode of the undo must not leave it completed on the server with nothing queued: the next
    /// pull would mark it played again. The episode either gets its (a) and (b) sent or stays durably queued to retry, with (a)
    /// keeping the stamp of the undo tap. (One 5xx is one bad entry: the pass goes on, and the episode before it was delivered.)
    func test_undo_aTransientFailure_leavesTheUnsentUncompleteDurablyQueued_andTheRetryDeliversIt() async throws {
        makeShow()
        let spy = UndoSpy()
        let delivered = await markAllPlayedAndDeliver(spy)
        let entry = try XCTUnwrap(delivered)
        await spy.failUncomplete(for: url(2), with: YourPodsProError.serverError(500))

        manager.undoBulkAction(entry)
        await manager.bulkUndoPushTask?.value

        XCTAssertEqual(manager.episodeActionSync.pendingUncompleteGuids(), ["undo-2"],
                       "the failed one stays queued; the one before it was delivered in the same pass")
        XCTAssertFalse(episode(2).isPlayed, "the local undo stands")
        let firstPass = await spy.calls

        // The next sync's drain (the orchestrator calls it with the pending hide / favorite pushes).
        await spy.clearUncompleteFailures()
        await spy.reset()
        await manager.drainPendingHiddenAndFavoritePushes(using: spy)
        await manager.flushPendingEpisodeActions()

        let events = await spy.events
        XCTAssertNotNil(indexOf("uncomplete:\(url(2))", in: events), "\(events)")
        XCTAssertNil(indexOf("uncomplete:\(url(1))", in: events), "the delivered one is not sent again")
        XCTAssertTrue(manager.episodeActionSync.pendingUncompleteGuids().isEmpty)
        let calls = await spy.calls
        let stamps = Set((firstPass + calls).compactMap { call -> Date? in if case let .uncomplete(_, stamp) = call { return stamp } else { return nil } })
        XCTAssertEqual(stamps.count, 1, "both carry the one stamp of the undo tap, not the time of the retry")
        XCTAssertLessThan(try XCTUnwrap(stamps.first), Date().addingTimeInterval(-0.0001))
        let uploads = calls.compactMap { call -> [EpisodeAction]? in if case let .upload(a) = call { return a } else { return nil } }.flatMap { $0 }
        XCTAssertEqual(uploads.filter { $0.episode == url(2) }.map(\.position), [600], "(b) follows its (a)")
        XCTAssertGreaterThan(try XCTUnwrap(indexOf("upload:", in: events)), try XCTUnwrap(indexOf("uncomplete:\(url(2))", in: events)))
    }

    /// A kill mid-loop: (b) for an episode whose (a) has landed must already be queued durably, not held in a local variable
    /// until the whole loop is done (left at 0:00 on the server, the gap5-4 bug itself).
    func test_undo_theRestoredPosition_isQueuedAtOnceWhenItsUncompleteLands() async throws {
        makeShow(episodes: 4)                                   // 1: at 0, 2: at 600, 3: played before, 4: at 600
        let spy = UndoSpy()
        let delivered = await markAllPlayedAndDeliver(spy)
        let entry = try XCTUnwrap(delivered)
        let manager = self.manager!
        let seenAtTheLastUncomplete = LockedBox<[String]>([])
        await spy.setBeforeUncomplete { url in
            guard url.hasSuffix("undo-4.mp3") else { return }
            let queued = await MainActor.run { manager.episodeActionSync.outbox.values.compactMap { $0.action.guid } }
            seenAtTheLastUncomplete.set(queued)
        }

        manager.undoBulkAction(entry)
        await manager.bulkUndoPushTask?.value

        XCTAssertTrue(seenAtTheLastUncomplete.value.contains("undo-2"),
                      "when episode 4's (a) was sent, episode 2's (b) was already in the outbox: \(seenAtTheLastUncomplete.value)")
    }

    /// While an undo's uncomplete is still on its way, a pulled `completed: true` for the episode is the stale state the undo
    /// is taking back; applying it would mark the episode played again.
    func test_aPulledCompletion_doesNotMarkAnUndoneEpisodePlayedAgain_whileItsUncompleteIsPending() async throws {
        makeShow()
        let spy = UndoSpy()
        let delivered = await markAllPlayedAndDeliver(spy)
        let entry = try XCTUnwrap(delivered)
        await spy.failUncomplete(for: url(1), with: YourPodsProError.serverError(500))
        manager.undoBulkAction(entry)
        await manager.bulkUndoPushTask?.value
        XCTAssertFalse(episode(1).isPlayed, "precondition")
        XCTAssertTrue(manager.episodeActionSync.pendingUncompleteGuids().contains("undo-1"), "precondition")

        _ = manager.episodeActionSync.applyCompletedChanges([CompletedStateChange(guid: "undo-1")])

        XCTAssertFalse(episode(1).isPlayed, "the pulled completion is the state the undo is taking back")
    }

    // MARK: - An unsent position the bulk finish overwrote (rv-4)

    /// Offline, the outbox holds this episode's play at 10:00 under its key. Mark All Played overwrites that key with the
    /// finish; the undo takes the finish away. The server was never told about the finish, so it is told nothing, but it
    /// still has not heard the 10:00 the listener reached: that position (the original action, with its own stamp) goes back
    /// into the queue.
    func test_undo_anUnsentPositionTheBulkFinishOverwrote_isQueuedAgain_withItsOriginalStamp() async throws {
        makeShow()
        let spy = UndoSpy()
        await spy.setUploadFailure(YourPodsProError.connectionFailed(host: "h", reason: "offline"))
        manager.setSyncClient(spy, deviceId: "undo-device")
        let observedAt = 1_700_000_100
        manager.episodeActionSync.enqueueOutboxAction(EpisodeAction(
            podcast: feedUrl, episode: url(2), guid: "undo-2", action: "play", timestamp: observedAt,
            position: 600, started: 0, total: 1800, device: "undo-device"))

        manager.markAllEpisodesAsPlayed(for: podcast)
        await manager.bulkPlayedUploadTask?.value
        XCTAssertEqual(manager.episodeActionSync.outbox["undo-2"]?.action.position, 1800, "precondition: the finish replaced it")
        let entry = try XCTUnwrap(manager.mostRecentBulkAction(for: podcast))
        await spy.reset()

        manager.undoBulkAction(entry)
        await manager.bulkUndoPushTask?.value

        let attempts = await spy.uncompleteAttempts
        XCTAssertTrue(attempts.isEmpty, "the server never heard of the finish")
        let restored = try XCTUnwrap(manager.episodeActionSync.outbox["undo-2"]?.action)
        XCTAssertEqual(restored.position, 600)
        XCTAssertEqual(restored.timestamp, observedAt, "the stamp the position was observed at, not the time of the undo")
        XCTAssertNil(manager.episodeActionSync.outbox["undo-1"], "an episode that had no unsent position has nothing to restore")
    }

    /// The same on gPodder. A gPodder profile queues no completion, so "nothing went out" is decided by
    /// the play alone: the unsent 10:00 goes back with its own stamp. Restamped at undo time it would read as the newest
    /// `play` in every other gPodder app and could win over a later position made elsewhere.
    func test_undo_onGPodder_anUnsentPositionTheBulkFinishOverwrote_isQueuedAgain_withItsOriginalStamp() async throws {
        useProfile(.gpodder)
        makeShow()
        let spy = UndoSpy()
        await spy.setUploadFailure(YourPodsProError.connectionFailed(host: "h", reason: "offline"))
        manager.setSyncClient(spy, deviceId: "undo-device")
        let observedAt = 1_700_000_100
        manager.episodeActionSync.enqueueOutboxAction(EpisodeAction(
            podcast: feedUrl, episode: url(2), guid: "undo-2", action: "play", timestamp: observedAt,
            position: 600, started: 0, total: 1800, device: "undo-device"))

        manager.markAllEpisodesAsPlayed(for: podcast)
        await manager.bulkPlayedUploadTask?.value
        XCTAssertEqual(manager.episodeActionSync.outbox["undo-2"]?.action.position, 1800, "precondition: the finish replaced it")
        XCTAssertTrue(manager.episodeActionSync.completionOutbox.isEmpty, "precondition: gPodder queues no completion")
        let entry = try XCTUnwrap(manager.mostRecentBulkAction(for: podcast))
        await spy.reset()

        manager.undoBulkAction(entry)
        await manager.bulkUndoPushTask?.value

        let restored = try XCTUnwrap(manager.episodeActionSync.outbox["undo-2"]?.action)
        XCTAssertEqual(restored.position, 600)
        XCTAssertEqual(restored.timestamp, observedAt, "the stamp the position was observed at, not the time of the undo")
        XCTAssertNotEqual(manager.episodeActionSync.outbox["undo-1"]?.action.position, 1800, "the unsent finish is cancelled")
    }

    // MARK: - A stale snapshot action is not sent (rv-7)

    /// The flush sends from a snapshot taken when it started. A key removed and filed again while an earlier chunk is on the
    /// wire holds a newer entry; the snapshot's older action must not go out in its place.
    func test_flush_doesNotSendASnapshotActionWhoseKeyWasFiledAgainMeanwhile() async throws {
        makeShow()
        let spy = UndoSpy()
        manager.setSyncClient(spy, deviceId: "undo-device")
        for n in 1...120 {
            manager.episodeActionSync.enqueueOutboxAction(EpisodeAction(
                podcast: feedUrl, episode: "https://example.com/flush-\(n).mp3", guid: "flush-\(n)", action: "play",
                timestamp: 1_700_000_000 + n, position: 10, started: 0, total: 3600, device: "undo-device"))
        }
        await spy.setParkUploads(true)
        let flush = Task { await manager.flushPendingEpisodeActions() }
        await waitUntil("the first chunk to be on the wire") { await spy.uploadParked }

        // Every entry is filed again with a newer reading while that chunk is out.
        for n in 1...120 {
            manager.episodeActionSync.enqueueOutboxAction(EpisodeAction(
                podcast: feedUrl, episode: "https://example.com/flush-\(n).mp3", guid: "flush-\(n)", action: "play",
                timestamp: 1_700_000_500 + n, position: 999, started: 0, total: 3600, device: "undo-device"))
        }
        await spy.setParkUploads(false)
        await spy.releaseUpload()
        await flush.value

        let calls = await spy.calls
        let uploads = calls.compactMap { call -> [EpisodeAction]? in if case let .upload(a) = call { return a } else { return nil } }
        XCTAssertEqual(uploads.count, 1, "only the chunk already on the wire went out; the stale snapshot actions behind it did not")
        XCTAssertTrue(manager.episodeActionSync.outbox.values.allSatisfy { $0.action.position == 999 },
                      "and every key still holds the newer reading, queued for the next flush")
        XCTAssertEqual(manager.episodeActionSync.outbox.count, 120)
    }

    // MARK: - gPodder

    /// A gPodder server has no uncomplete and no sticky-true merge: its other apps read the newest `play`. The undo used to
    /// publish the relisten marker (`play` at 0, total 0) for every restored episode, so the half-listened one read 0:00 in
    /// every other gPodder app too. It publishes the true position for that one, the marker for the one that was at 0.
    func test_undo_onGPodder_publishesTheTruePositionForAPartListenedEpisode_andTheMarkerForTheOtherOne() async throws {
        useProfile(.gpodder)
        makeShow()
        let spy = UndoSpy()
        let delivered = await markAllPlayedAndDeliver(spy)
        let entry = try XCTUnwrap(delivered)

        manager.undoBulkAction(entry)
        await manager.bulkUndoPushTask?.value
        await manager.flushPendingEpisodeActions()

        let calls = await spy.calls
        let uploads = calls.compactMap { call -> [EpisodeAction]? in if case let .upload(a) = call { return a } else { return nil } }.flatMap { $0 }
        let e2 = uploads.last { $0.episode == url(2) }
        let e1 = uploads.last { $0.episode == url(1) }
        XCTAssertEqual(e2?.position, 600, "the half-listened episode keeps its place in every other gPodder app")
        XCTAssertEqual(e1?.position, 0, "the one that was at 0 is marked for a relisten, as before")
    }

    // MARK: - Undo of Mark as Unplayed

    /// It pushed nothing: the device read played again while the server stayed unplayed. Played again is a completion, queued
    /// durably with the time of the undo.
    func test_undoOfMarkAsUnplayed_playsTheEpisodeAgain_onTheServerToo() async throws {
        makeShow()
        let spy = UndoSpy()
        manager.setSyncClient(spy, deviceId: "undo-device")
        manager.markEpisodesAsUnplayed([episode(3)], for: podcast)
        let entry = try XCTUnwrap(manager.mostRecentBulkAction(for: podcast))
        XCTAssertFalse(episode(3).isPlayed, "precondition")
        await spy.reset()
        let before = Date()

        manager.undoBulkAction(entry)
        await manager.bulkUndoPushTask?.value

        XCTAssertTrue(episode(3).isPlayed)
        let calls = await spy.calls
        let completions = calls.compactMap { call -> Date? in
            if case let .position(url, _, completed, stamp) = call, url == self.url(3), completed == true { return stamp } else { return nil }
        }
        XCTAssertEqual(completions.count, 1, "the server hears the episode is played again")
        XCTAssertGreaterThanOrEqual(completions.first ?? .distantPast, before.addingTimeInterval(-1))
    }

    /// S10a: the completion an undone Mark as Unplayed queues is built from the `Episode`, and names it and its show as every
    /// other completion does, so the web player lists the replayed play.
    func test_undoOfMarkAsUnplayed_theReplayedCompletion_carriesTheEpisodesMetadata() async throws {
        makeShow()
        let spy = UndoSpy()
        manager.setSyncClient(spy, deviceId: "undo-device")
        manager.markEpisodesAsUnplayed([episode(3)], for: podcast)
        let entry = try XCTUnwrap(manager.mostRecentBulkAction(for: podcast))

        manager.undoBulkAction(entry)
        await manager.bulkUndoPushTask?.value

        let metadata = await spy.rowMetadataByUrl[url(3)]
        XCTAssertEqual(metadata, PlaybackRowMetadata(title: "Episode 3", podcastTitle: "Undo Show", artUrl: nil),
                       "the replayed completion names its episode and its show; this episode has no artwork and the show no logo")
    }

    /// rvb-2: (b) is the position the listener was at when they undid. If they listened further (or marked the episode again)
    /// while (a) was waiting to be delivered, (b) is stale and must not overwrite the newer play.
    func test_undo_bIsSkipped_whenThePlayHasMovedOnSinceTheUndo() async throws {
        makeShow()
        let spy = UndoSpy()
        let delivered = await markAllPlayedAndDeliver(spy)
        let entry = try XCTUnwrap(delivered)
        await spy.failUncomplete(for: url(2), with: YourPodsProError.connectionFailed(host: "h", reason: "offline"))
        manager.undoBulkAction(entry)
        await manager.bulkUndoPushTask?.value
        let owed = try XCTUnwrap(manager.episodeActionSync.pendingUncompletes()["undo-2"])
        let restoredStamp = try XCTUnwrap(owed.restoredTimestamp)

        // The listener carries on from 600 s while (a) is still queued.
        manager.episodeActionSync.enqueueOutboxAction(EpisodeAction(
            podcast: feedUrl, episode: url(2), guid: "undo-2", action: "play", timestamp: restoredStamp + 30, position: 900,
            started: 0, total: 1800, device: "undo-device"))
        await spy.clearUncompleteFailures()
        await manager.drainPendingHiddenAndFavoritePushes(using: spy)

        XCTAssertTrue(manager.episodeActionSync.pendingUncompleteGuids().isEmpty, "(a) was delivered")
        XCTAssertEqual(manager.episodeActionSync.outbox.values.filter { $0.action.guid == "undo-2" }.map(\.action.position), [900],
                       "(b) did not replace the newer queued play")
        XCTAssertEqual(manager.episodeActionSync.actionMap["undo-2"]?.position, 900)
    }

    private func pendingKey() -> String { "pendingUncompletes_\(profileId)" }

    /// Writes pending uncompletes as an earlier session would have left them.
    private func plantPending(_ entries: [String: EpisodeActionSyncService.PendingUncomplete]) throws {
        UserDefaults.standard.set(try JSONEncoder().encode(entries), forKey: pendingKey())
    }

    private func owedEntry(_ n: Int, stamp: Date, restoredPosition: Int? = nil, restoredTimestamp: Int? = nil)
        -> EpisodeActionSyncService.PendingUncomplete {
        .init(podcastUrl: feedUrl, episodeUrl: url(n), stamp: stamp, restoredPosition: restoredPosition,
              restoredTotal: 1800, restoredTimestamp: restoredTimestamp)
    }

    /// rvb-3: one entry the server always fails must not starve the others, and a run of server errors still ends the pass.
    /// Entries that failed go behind the healthy ones on the next pass.
    func test_drainPendingUncompletes_failedEntriesGoBehindHealthyOnes_andThreeServerErrorsInARowEndThePass() async throws {
        makeShow(episodes: 8)                                    // reopened: 1, 2, 4, 5, 6, 7, 8
        let spy = UndoSpy()
        let delivered = await markAllPlayedAndDeliver(spy)
        let entry = try XCTUnwrap(delivered)
        for n in [1, 2, 4] { await spy.failUncomplete(for: url(n), with: YourPodsProError.serverError(500)) }

        manager.undoBulkAction(entry)
        await manager.bulkUndoPushTask?.value

        let first = await spy.uncompleteAttempts
        XCTAssertEqual(first, [url(1), url(2), url(4)], "three server errors in a row end the pass; not the first one")

        await spy.reset()
        await manager.episodeActionSync.drainPendingUncompletes(using: spy)

        let second = await spy.uncompleteAttempts
        XCTAssertEqual(Array(second.prefix(4)), [url(5), url(6), url(7), url(8)], "the healthy entries go first: \(second)")
        XCTAssertEqual(manager.episodeActionSync.pendingUncompleteGuids(), ["undo-1", "undo-2", "undo-4"])
    }

    /// rvb-3: a dropped connection says the rest will meet the same wall, as a 5xx run does.
    func test_drainPendingUncompletes_aDroppedConnectionEndsThePass() async throws {
        makeShow()
        let spy = UndoSpy()
        let delivered = await markAllPlayedAndDeliver(spy)
        let entry = try XCTUnwrap(delivered)
        await spy.failUncomplete(for: url(1), with: YourPodsProError.connectionFailed(host: "h", reason: "offline"))

        manager.undoBulkAction(entry)
        await manager.bulkUndoPushTask?.value

        let attempts = await spy.uncompleteAttempts
        XCTAssertEqual(attempts, [url(1)], "no request is sent into a dead connection for each queued entry")
        XCTAssertEqual(manager.episodeActionSync.pendingUncompleteGuids(), ["undo-1", "undo-2"])
    }

    /// rvb-3: an entry that has been stuck for over 30 days is dropped (logged), and its guid stops blocking a genuine later
    /// completion pulled from the server. One 29 days old is still owed.
    func test_anExpiredPendingUncomplete_isDroppedUnsent_andStopsBlockingAPulledCompletion() async throws {
        makeShow()
        let spy = UndoSpy()
        manager.setSyncClient(spy, deviceId: "undo-device")
        let day: TimeInterval = 86_400
        try plantPending([
            "undo-1": owedEntry(1, stamp: Date().addingTimeInterval(-31 * day)),
            "undo-2": owedEntry(2, stamp: Date().addingTimeInterval(-29 * day)),
        ])
        XCTAssertFalse(episode(1).isPlayed, "precondition")

        _ = manager.episodeActionSync.applyCompletedChanges([CompletedStateChange(guid: "undo-1"), CompletedStateChange(guid: "undo-2")])
        XCTAssertTrue(episode(1).isPlayed, "a 31-day-old entry no longer blocks a pulled completion")
        XCTAssertFalse(episode(2).isPlayed, "a 29-day-old one still does")

        await manager.episodeActionSync.drainPendingUncompletes(using: spy)

        let attempts = await spy.uncompleteAttempts
        XCTAssertEqual(attempts, [url(2)], "the expired uncomplete is dropped without being sent")
        XCTAssertTrue(manager.episodeActionSync.pendingUncompleteGuids().isEmpty)
    }

    /// rvb-4: the undo takes the queued completion back and the user marks the episode played again while the first request
    /// is still on the wire. Its success must not delete the NEW unsent completion.
    func test_drainCompletionOutbox_aSuccessDoesNotDeleteACompletionQueuedAgainMeanwhile() async throws {
        makeShow()
        let spy = UndoSpy()
        manager.setSyncClient(spy, deviceId: "undo-device")
        let service: EpisodeActionSyncService = manager.episodeActionSync
        let first = Date(timeIntervalSince1970: 1_700_000_100)
        let second = Date(timeIntervalSince1970: 1_700_000_200)
        func completion(_ at: Date) -> PendingCompletion {
            PendingCompletion(podcastUrl: feedUrl, episodeUrl: url(1), episodeGuid: "undo-1", durationSec: 1800, eventTime: at,
                              positionSec: 1800)
        }
        service.enqueueCompletion(completion(first))
        await spy.setParkPlaybacks(true)
        let drain = Task { await service.drainCompletionOutbox(using: spy, baselines: nil) }
        await waitUntil("the completion to be on the wire") { await spy.playbackParked }

        _ = service.beginCancellingPlayState(forGuids: ["undo-1"], pendingUncompletes: [:])     // the undo
        service.enqueueCompletion(completion(second))                                          // marked played again
        await spy.setParkPlaybacks(false)
        await spy.releasePlayback()
        await drain.value

        XCTAssertEqual(service.completionOutbox["undo-1"]?.eventTime, second, "the new completion is still queued")
    }

    /// rvb-5: recording and clearing the pending uncompletes is one write each, not one per episode (a 700-episode undo
    /// re-encoded the whole dictionary 1400 times on the main thread).
    func test_undo_writesThePendingStoreOncePerBatch() async throws {
        makeShow(episodes: 12)
        let spy = UndoSpy()
        let delivered = await markAllPlayedAndDeliver(spy)
        let entry = try XCTUnwrap(delivered)
        let before = manager.episodeActionSync.pendingUncompleteWriteCount

        manager.undoBulkAction(entry)
        let afterTap = manager.episodeActionSync.pendingUncompleteWriteCount
        await manager.bulkUndoPushTask?.value
        let afterDrain = manager.episodeActionSync.pendingUncompleteWriteCount

        XCTAssertEqual(afterTap - before, 1, "eleven episodes recorded in one write")
        XCTAssertEqual(afterDrain - afterTap, 1, "and cleared in one write")
        XCTAssertTrue(manager.episodeActionSync.pendingUncompleteGuids().isEmpty)
    }

    /// rvb-6: the hide / unhide restores run in a tracked task that backgrounding (or a second undo) cancels. They are
    /// recorded in the pending-hidden store at the tap, so a cancelled task leaves them to the next sync's drain. Undoing a
    /// bulk hide: only a hide or an unhide has hidden state to restore.
    func test_undo_theHideRestores_surviveACancelledPushTask() async throws {
        makeShow()
        let spy = UndoSpy()
        manager.setSyncClient(spy, deviceId: "undo-device")
        let hidden = await manager.hideEpisodes(podcast.episodes).value
        XCTAssertTrue(hidden)
        let entry = try XCTUnwrap(manager.mostRecentBulkAction(for: podcast))
        XCTAssertEqual(entry.kind, .hide)
        // The hide's own push clears its pending records by guid when it lands: let it land first.
        await waitUntil("the hide push to land") { self.manager.episodeActionSync.pendingHiddenPushes().isEmpty }

        manager.undoBulkAction(entry)
        manager.bulkUndoPushTask?.cancel()                          // what backgrounding or a second undo does
        await manager.bulkUndoPushTask?.value

        let owedUnhides = manager.episodeActionSync.pendingHiddenPushes().filter { !$0.value.hidden }
        XCTAssertTrue(["undo-1", "undo-2"].allSatisfy { owedUnhides[$0] != nil }, "recorded durably: \(owedUnhides.keys.sorted())")

        await manager.drainPendingHiddenAndFavoritePushes(using: spy)

        let sent = await spy.unhides.flatMap { $0 }
        XCTAssertTrue(sent.contains(url(1)) && sent.contains(url(2)), "the next sync's drain sends them: \(sent)")
        XCTAssertTrue(manager.episodeActionSync.pendingHiddenPushes().isEmpty)
    }

    /// rvb-9: a second undo while the first's request is still on the wire resets what is watched for the episode; the
    /// first's finish must not read an empty record as "nothing went out" and drop the owed (a).
    func test_finishCancelling_anEmptyOutcomeRecordIsUnknown_andKeepsTheOwedUncomplete() async throws {
        makeShow()
        let spy = UndoSpy()
        manager.setSyncClient(spy, deviceId: "undo-device")
        let service: EpisodeActionSyncService = manager.episodeActionSync
        let owed = ["undo-1": owedEntry(1, stamp: Date())]
        func endOfEpisodePlay() -> EpisodeAction {
            EpisodeAction(podcast: feedUrl, episode: url(1), guid: "undo-1", action: "play", timestamp: 1_700_000_100,
                          position: 1800, started: 0, total: 1800, device: "undo-device")
        }
        func queuedCompletion() -> PendingCompletion {
            PendingCompletion(podcastUrl: feedUrl, episodeUrl: url(1), episodeGuid: "undo-1", durationSec: 1800,
                              eventTime: Date(timeIntervalSince1970: 1_700_000_100), positionSec: 1800)
        }
        service.enqueueOutboxAction(endOfEpisodePlay())
        service.enqueueCompletion(queuedCompletion())                // a full bulk mark: play and completion both queued
        await spy.setParkUploads(true)
        let flush = Task { await service.flushOutbox() }
        await waitUntil("the flush to be on the wire") { await spy.uploadParked }

        let firstUndo = service.beginCancellingPlayState(forGuids: ["undo-1"], pendingUncompletes: owed)
        service.enqueueOutboxAction(endOfEpisodePlay())              // marked played again while the request is out
        service.enqueueCompletion(queuedCompletion())
        let secondUndo = service.beginCancellingPlayState(forGuids: ["undo-1"], pendingUncompletes: owed)
        await spy.setParkUploads(false)
        await spy.releaseUpload()
        await flush.value

        _ = await service.finishCancellingPlayState(firstUndo)
        let nothingWentOut = await service.finishCancellingPlayState(secondUndo)

        XCTAssertFalse(nothingWentOut.contains("undo-1"), "the request was acknowledged: something went out")
        XCTAssertEqual(service.pendingUncompleteGuids(), ["undo-1"], "the owed (a) is kept")
    }

    /// rvb-11: the outbox file is global; an entry another profile queued is not this profile's to cancel, restore or drop.
    func test_aProfilesCancelRestoreAndDrop_neverTouchAnotherProfilesOutboxEntries() async throws {
        makeShow()
        let spy = UndoSpy()
        manager.setSyncClient(spy, deviceId: "undo-device")
        let service: EpisodeActionSyncService = manager.episodeActionSync
        let foreign = EpisodeAction(podcast: feedUrl, episode: url(1), guid: "undo-1", action: "play", timestamp: 1_700_000_050,
                                    position: 321, started: 0, total: 1800, device: "undo-device")
        UserDefaults.standard.set("other-profile", forKey: "activeProfileId")
        service.enqueueOutboxAction(foreign)
        UserDefaults.standard.set(profileId, forKey: "activeProfileId")
        XCTAssertEqual(service.outbox.count, 1, "precondition")

        XCTAssertTrue(service.unsentPlayActions(forGuids: ["undo-1"]).isEmpty, "not this profile's unsent position")
        _ = service.beginCancellingPlayState(forGuids: ["undo-1"], pendingUncompletes: [:])
        XCTAssertEqual(service.outbox.count, 1, "the cancel left it queued")

        _ = await service.uploadActionMap(using: spy, waitForRetryAfter: { _ in })      // delivers the same (episode, stamp)
        XCTAssertEqual(service.outbox.count, 1, "and delivering the same action did not drop it from the other profile's queue")
    }

    /// rvb-13: (b)s go out as versionless arrays of at most 50 (the outbox flush), never one request per episode, and each
    /// only after its own (a).
    func test_undo_ofManyEpisodes_sendsTheRestoredPositionsInBatchesOfAtMostFifty() async throws {
        makeShow(episodes: 120)                                  // reopened: all but #3; (b) for #2 and #4...#120
        let spy = UndoSpy()
        let delivered = await markAllPlayedAndDeliver(spy)
        let entry = try XCTUnwrap(delivered)

        manager.undoBulkAction(entry)
        await manager.bulkUndoPushTask?.value

        let calls = await spy.calls
        let batches = calls.compactMap { call -> [EpisodeAction]? in if case let .upload(a) = call { return a } else { return nil } }
        XCTAssertEqual(batches.map(\.count), [50, 50, 18], "one request per 50, not per episode")
        let events = await spy.events
        XCTAssertGreaterThan(try XCTUnwrap(indexOf("upload:", in: events)), try XCTUnwrap(events.lastIndex { $0.hasPrefix("uncomplete:") } ),
                             "every (a) is sent before the first batch (each (b) is queued only after its own (a))")
    }

    /// rvb-13: the limit is 600 requests a minute per IP, shared by the household. (a)s are paced to five a second at most.
    func test_undo_pacesTheUncompletes_toFiveASecond() async throws {
        makeShow(episodes: 12)
        let spy = UndoSpy()
        let delivered = await markAllPlayedAndDeliver(spy)
        let entry = try XCTUnwrap(delivered)
        let clock = LockedBox<Date>(Date(timeIntervalSince1970: 2_000_000_000))
        let sentAt = LockedBox<[Date]>([])
        let sleeps = LockedBox<Int>(0)
        let service: EpisodeActionSyncService = manager.episodeActionSync
        service.uncompleteMinInterval = 0.2
        service.uncompleteClock = { clock.value }
        service.uncompleteSleep = { seconds in sleeps.set(sleeps.value + 1); clock.set(clock.value.addingTimeInterval(seconds)) }
        await spy.setBeforeUncomplete { _ in sentAt.set(sentAt.value + [clock.value]) }

        manager.undoBulkAction(entry)
        await manager.bulkUndoPushTask?.value

        let times = sentAt.value
        XCTAssertEqual(times.count, 11)
        for (earlier, later) in zip(times, times.dropFirst()) {
            XCTAssertGreaterThanOrEqual(later.timeIntervalSince(earlier), 0.2 - 0.0001, "two (a)s closer than the pace allows")
        }
        XCTAssertEqual(sleeps.value, 10, "the first (a) goes at once; each other waits for the pace")
    }

    /// rvb-13: the wait for the pace is cancellable (backgrounding), and a cancelled pass leaves the rest owed.
    func test_undo_aCancelWhilePacing_endsThePass_andLeavesTheRestOwed() async throws {
        makeShow(episodes: 6)
        let spy = UndoSpy()
        let delivered = await markAllPlayedAndDeliver(spy)
        let entry = try XCTUnwrap(delivered)
        let service: EpisodeActionSyncService = manager.episodeActionSync
        manager.undoBulkAction(entry)
        manager.bulkUndoPushTask?.cancel()
        await manager.bulkUndoPushTask?.value                        // nothing was sent: it was cancelled first
        await spy.reset()
        let fixed = Date(timeIntervalSince1970: 2_000_000_000)
        service.uncompleteMinInterval = 60
        service.uncompleteClock = { fixed }
        service.uncompleteSleep = { seconds in try? await Task.sleep(for: .seconds(seconds)) }       // returns when cancelled

        let pass = Task { await service.drainPendingUncompletes(using: spy) }
        await waitUntil("the first uncomplete") { await spy.uncompleteAttempts.count == 1 }
        pass.cancel()
        _ = await pass.value

        let attempts = await spy.uncompleteAttempts
        XCTAssertEqual(attempts.count, 1, "the cancelled wait sent nothing more")
        XCTAssertEqual(service.pendingUncompleteGuids().count, 4, "the rest stay owed")
    }

    /// rvb-14/rvb-17: an (a) the server refuses for good (400, 404, 422) is dropped once another (a) has landed in the pass (so
    /// the refusal is about that episode); account-state answers (401, 402, 403) belong to the account and keep it, and so does
    /// everything that can pass: a 408 Request Timeout is transient, and any other 4xx is not this episode's refusal either.
    func test_anUncompleteTheServerRefusesForGood_isDropped_butAccountStateAnswersKeepIt() async throws {
        let cases: [(error: Error, dropped: Bool)] = [
            (YourPodsProError.httpError(400), true), (YourPodsProError.httpError(404), true), (YourPodsProError.httpError(422), true),
            (YourPodsProError.unauthorized, false), (YourPodsProError.accountLocked, false),
            (YourPodsProError.subscriptionRequired(nil), false), (YourPodsProError.httpError(408), false),
            (YourPodsProError.httpError(405), false), (YourPodsProError.httpError(413), false),
        ]
        for c in cases {
            try await tearDown()
            try await setUp()
            makeShow(episodes: 2)
            let spy = UndoSpy()
            let delivered = await markAllPlayedAndDeliver(spy)
            let entry = try XCTUnwrap(delivered)
            await spy.failUncomplete(for: url(1), with: c.error)

            manager.undoBulkAction(entry)
            await manager.bulkUndoPushTask?.value

            XCTAssertEqual(!manager.episodeActionSync.pendingUncompleteGuids().contains("undo-1"), c.dropped, "\(c.error)")
        }
    }

    /// rvb-14: a (b) the server refuses for good must not stay in the outbox forever, blocking every flush behind it. The
    /// chunk is told apart one entry at a time so the ones that can be delivered are.
    func test_aRestoredPositionTheServerRefusesForGood_isDropped_andTheOthersInItsChunkAreDelivered() async throws {
        makeShow(episodes: 4)                                     // (b) for #2 and #4
        let spy = UndoSpy()
        let delivered = await markAllPlayedAndDeliver(spy)
        let entry = try XCTUnwrap(delivered)
        await spy.failUpload(containing: url(4), with: YourPodsProError.httpError(422))

        manager.undoBulkAction(entry)
        await manager.bulkUndoPushTask?.value

        let calls = await spy.calls
        let uploaded = calls.compactMap { call -> [EpisodeAction]? in if case let .upload(a) = call { return a } else { return nil } }.flatMap { $0 }
        XCTAssertEqual(uploaded.map(\.episode), [url(2)], "the deliverable position went out on its own")
        XCTAssertTrue(manager.episodeActionSync.outbox.isEmpty, "the refused one is dropped, not retried forever")
        let attempts = await spy.uploadAttempts
        await manager.flushPendingEpisodeActions()
        let after = await spy.uploadAttempts
        XCTAssertEqual(after, attempts, "nothing is left to send")
    }

    // MARK: - The breaker (rvb-16) and the request timeout (rvb-17)

    /// rvb-16: /playback/sync answers 400 only for a whole-body problem (an item without an episodeUrl is skipped, never
    /// refused), so a permanent 4xx on a chunk means an encoding bug, a proxy or a server regression, not one bad entry. When
    /// every entry of the chunk is refused on its own, nothing is dropped and the flush stops after three.
    func test_aChunkRefusedForGood_whereEverySingleIsRefused_dropsNothing_andTheFlushStopsAfterThree() async throws {
        makeShow(episodes: 8)                                     // (b) for #2 and #4...#8: six entries
        let spy = UndoSpy()
        let delivered = await markAllPlayedAndDeliver(spy)
        let entry = try XCTUnwrap(delivered)
        for n in [2, 4, 5, 6, 7, 8] { await spy.failUpload(containing: url(n), with: YourPodsProError.httpError(400)) }
        let before = await spy.uploadAttempts                     // the bulk mark's own upload

        manager.undoBulkAction(entry)
        await manager.bulkUndoPushTask?.value

        let attempts = await spy.uploadAttempts - before
        XCTAssertEqual(attempts, 4, "the chunk, then its first three entries one at a time; then the flush stops")
        XCTAssertEqual(manager.episodeActionSync.outbox.count, 6, "nothing is dropped: every entry stays queued")
    }

    /// rvb-16: once some entries of the chunk land on their own, the refusal is about the entry that was refused, and only
    /// that one is dropped, wherever it sits in the chunk.
    func test_aChunkRefusedForGood_whereOnlyOneSingleIsRefused_dropsOnlyThatOne() async throws {
        makeShow(episodes: 6)                                     // (b) for #2, #4, #5, #6
        let spy = UndoSpy()
        let delivered = await markAllPlayedAndDeliver(spy)
        let entry = try XCTUnwrap(delivered)
        await spy.failUpload(containing: url(5), with: YourPodsProError.httpError(422))

        manager.undoBulkAction(entry)
        await manager.bulkUndoPushTask?.value

        let calls = await spy.calls
        let uploaded = calls.compactMap { call -> [EpisodeAction]? in if case let .upload(a) = call { return a } else { return nil } }.flatMap { $0 }
        XCTAssertEqual(Set(uploaded.map(\.episode)), [url(2), url(4), url(6)])
        XCTAssertTrue(manager.episodeActionSync.outbox.isEmpty, "only the refused entry was dropped")
    }

    /// rvb-16: the paced (a)s get the same rule: three refused for good in a row is systemic. The pass stops and the rest stay
    /// owed, none dropped.
    func test_threeUncompletesRefusedForGoodInARow_stopThePass_andKeepTheRestOwed() async throws {
        makeShow(episodes: 8)                                     // reopened: 1, 2, 4, 5, 6, 7, 8
        let spy = UndoSpy()
        let delivered = await markAllPlayedAndDeliver(spy)
        let entry = try XCTUnwrap(delivered)
        for n in [1, 2, 4] { await spy.failUncomplete(for: url(n), with: YourPodsProError.httpError(400)) }

        manager.undoBulkAction(entry)
        await manager.bulkUndoPushTask?.value

        let attempts = await spy.uncompleteAttempts
        XCTAssertEqual(attempts, [url(1), url(2), url(4)], "the pass stops after three")
        XCTAssertEqual(manager.episodeActionSync.pendingUncompleteGuids().count, 7, "none is dropped")
    }

    /// rvb-17: 408 is Request Timeout, transient: an (a) that gets it is retried like a 5xx (kept; three in a row end the pass).
    func test_aRequestTimeoutOnAnUncomplete_isRetriedLikeA5xx() async throws {
        makeShow(episodes: 8)
        let spy = UndoSpy()
        let delivered = await markAllPlayedAndDeliver(spy)
        let entry = try XCTUnwrap(delivered)
        for n in [1, 2, 4] { await spy.failUncomplete(for: url(n), with: YourPodsProError.httpError(408)) }

        manager.undoBulkAction(entry)
        await manager.bulkUndoPushTask?.value

        let attempts = await spy.uncompleteAttempts
        XCTAssertEqual(attempts, [url(1), url(2), url(4)], "three timeouts in a row end the pass, as three 5xx do")
        XCTAssertEqual(manager.episodeActionSync.pendingUncompleteGuids().count, 7, "all stay owed")
    }

    /// rvb-17: a chunk of restored positions that times out (408) stays queued whole: it is not sent entry by entry and
    /// nothing is dropped.
    func test_aRequestTimeoutOnTheRestoredPositions_keepsThemQueued() async throws {
        makeShow(episodes: 4)                                     // (b) for #2 and #4
        let spy = UndoSpy()
        let delivered = await markAllPlayedAndDeliver(spy)
        let entry = try XCTUnwrap(delivered)
        await spy.failUpload(containing: url(4), with: YourPodsProError.httpError(408))
        let before = await spy.uploadAttempts

        manager.undoBulkAction(entry)
        await manager.bulkUndoPushTask?.value

        let attempts = await spy.uploadAttempts - before
        XCTAssertEqual(attempts, 1, "one request; a timeout is not a refusal to isolate")
        XCTAssertEqual(manager.episodeActionSync.outbox.count, 2)
    }

    /// rvb-14: the real `uncompletePlayback` encoder writes `clientUpdatedAt` as RFC 3339 with `Z` (or a `±hh:mm` offset), the
    /// form `/playback/sync` items use. The server parses it with Go's `time.RFC3339`: `+0000` does not parse, an unreadable
    /// stamp is silently replaced by the server's now (a retried (a) would land after (b)), and a number is a 400.
    func test_uncompleteBody_clientUpdatedAtIsRFC3339WithAColonOrZ() async throws {
        CapturingProtocol.bodies = []
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [CapturingProtocol.self]
        let client = YourPodsProClient(baseUrl: "https://api.yourpods.app", authProvider: StubAuthProvider(),
                                       session: URLSession(configuration: config))
        try await client.uncompletePlayback(podcastUrl: feedUrl, episodeUrl: url(1), episodeGuid: nil,
                                            clientUpdatedAt: Date(timeIntervalSince1970: 1_760_000_000.25))

        let sent = try XCTUnwrap(JSONSerialization.jsonObject(with: try XCTUnwrap(CapturingProtocol.bodies.first)) as? [String: Any])
        let stamp = try XCTUnwrap(sent["clientUpdatedAt"] as? String, "a string, not a number")
        let pattern = #"^\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}(\.\d+)?(Z|[+-]\d{2}:\d{2})$"#
        XCTAssertNotNil(stamp.range(of: pattern, options: .regularExpression), "not RFC 3339: \(stamp)")
    }

    // MARK: - The uncomplete body against the server's fixture

    private final class CapturingProtocol: URLProtocol {
        // Concurrency-safety: written by URLSession's loading thread during the request and read after it completes.
        nonisolated(unsafe) static var bodies: [Data] = []
        override class func canInit(with request: URLRequest) -> Bool { true }
        override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
        override func startLoading() {
            if let stream = request.httpBodyStream {
                stream.open()
                var data = Data()
                var buffer = [UInt8](repeating: 0, count: 1024)
                while stream.hasBytesAvailable {
                    let read = stream.read(&buffer, maxLength: buffer.count)
                    if read > 0 { data.append(buffer, count: read) }
                }
                stream.close()
                Self.bodies.append(data)
            } else if let body = request.httpBody {
                Self.bodies.append(body)
            }
            client?.urlProtocol(self, didReceive: HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!,
                                cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: Data())
            client?.urlProtocolDidFinishLoading(self)
        }
        override func stopLoading() {}
    }

    /// The server's `playback-uncomplete-request.json` fixture (vendored in
    /// `Fixtures/`): hand-written from the contract, not a snapshot. The real client's encoder must produce every key of its
    /// `canonical` body with the same value (the instant compared as an instant). The client sends two more keys
    /// (`podcastUrl`, `episodeGuid`), which the handler ignores. The undo's (a) is this request.
    func test_uncompleteBody_carriesTheFixturesCanonicalKeys() async throws {
        let url = try XCTUnwrap(Bundle(for: Self.self).url(forResource: "playback-uncomplete-request", withExtension: "json"),
                                "the fixture must be bundled with the tests")
        let fixture = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any])
        let canonical = try XCTUnwrap(fixture["canonical"] as? [String: Any])
        let stamp = try XCTUnwrap(ISO8601DateFormatter().date(from: try XCTUnwrap(canonical["clientUpdatedAt"] as? String)))

        CapturingProtocol.bodies = []
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [CapturingProtocol.self]
        let client = YourPodsProClient(baseUrl: "https://api.yourpods.app", authProvider: StubAuthProvider(),
                                       session: URLSession(configuration: config))
        try await client.uncompletePlayback(podcastUrl: "https://feeds.example.com/show.xml",
                                            episodeUrl: try XCTUnwrap(canonical["episodeUrl"] as? String),
                                            episodeGuid: nil, clientUpdatedAt: stamp)

        let sent = try XCTUnwrap(JSONSerialization.jsonObject(with: try XCTUnwrap(CapturingProtocol.bodies.first)) as? [String: Any])
        XCTAssertEqual(sent["episodeUrl"] as? String, canonical["episodeUrl"] as? String)
        let sentStamp = try XCTUnwrap(sent["clientUpdatedAt"] as? String)
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        XCTAssertEqual(formatter.date(from: sentStamp), stamp, "the same instant, in the format the handler parses")
        XCTAssertNil(sent["episode_url"], "camelCase endpoint: the snake_case form is legacy tolerance, never what the client sends")
    }
}

/// A value shared between an actor-isolated hook and the test body.
private final class LockedBox<T>: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: T
    init(_ value: T) { stored = value }
    var value: T { lock.withLock { stored } }
    func set(_ value: T) { lock.withLock { stored = value } }
}
