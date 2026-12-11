import XCTest
@testable import YourPods

/// Adding a moment or a topic to Up Next from its row in the results.
///
/// The queue half is `PlayerManager.addClipToUpNext`. The view half, `UltraClipQueueMenu`, cannot be built in a test without
/// the whole app behind it, so its rules are pinned by reading the source (as `UltraSurfaceWiringTests` does): the control is
/// DRAWN while the declaration switch holds and DISABLED while the store is off, and the two rows draw it.
@MainActor
final class ClipAddTests: XCTestCase {

    private var audio: AudioManager!
    private var player: PlayerManager!

    override func setUp() async throws {
        try await super.setUp()
        // The queue and its derived mirror are isolated from every other test.
        let suite = "ClipAdd.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        addTeardownBlock { defaults.removePersistentDomain(forName: suite) }
        audio = AudioManager(queueDefaults: defaults)
        try await audio.awaitQueueRestoration()
        player = PlayerManager(audioManager: audio)
        player.queuePushDebounce = .zero
        player.clipDeclarationSwitch = { true }
        player.ultraIsEnabled = { true }
    }

    override func tearDown() async throws {
        player = nil
        audio = nil
        try await super.tearDown()
    }

    // MARK: Builders

    private static let clipId = "ultra-moment:m1"
    private static let topicId = "ultra-topic:t1"

    private func episode(_ id: String) -> QueueItem {
        QueueItem(id: id, title: id, podcastTitle: "Pod", audioUrl: "https://cdn.example.com/\(id).mp3",
                  artworkUrl: nil, durationSeconds: 3600, positionSeconds: 0,
                  podcastUrl: "https://feed.example.com/rss", pubDate: nil)
    }

    private func source(guid: String = "ep-1") -> UltraRunSource {
        UltraRunSource(episodeGuid: guid, podcastUrl: "https://feed.example.com/rss",
                       audioUrl: "https://cdn.example.com/\(guid).mp3", episodeTitle: "Source Episode",
                       podcastTitle: "Pod", artworkUrl: nil, durationSeconds: 3600)
    }

    private func moment(_ id: String = ClipAddTests.clipId) throws -> UltraRun {
        try XCTUnwrap(UltraRun(moment: UltraMoment(id: id, startSec: 100, endSec: 160, title: "A Moment", quote: nil)))
    }

    private func topic(_ id: String = ClipAddTests.topicId) throws -> UltraRun {
        try XCTUnwrap(UltraRun(topic: UltraTopic(id: id, title: "A Topic", summary: nil,
                                                 parts: [UltraPart(startSec: 10, endSec: 70), UltraPart(startSec: 200, endSec: 260)],
                                                 totalSec: nil, played: false)))
    }

    func test_parkedRestoreReturnsActualExistingClipOutcome_inListenerCommandOrder() async throws {
        let fixture = try AudioPersistenceFixture()
        defer { try? fixture.cleanUp() }
        let existing = try moment()
        let incoming = try topic()
        let src = source()
        let existingRow = QueueItem.clipRow(QueueClip(run: existing, episodeGuid: src.episodeGuid), source: src)
        let snapshot = QueueSnapshot(revision: 1, queue: [episode("ep-a"), existingRow], currentItem: nil,
                                     position: 0, playbackEventTime: .distantPast, heardSinceStart: 0, leftByNext: [])
        _ = try await QueueSnapshotStore(fileURL: fixture.fileURL).write(snapshot)
        let gate = SnapshotTestGate()
        let parked = expectation(description: "queue read parked")
        audio = AudioManager(queueDefaults: fixture.defaults,
            queueSnapshotStore: QueueSnapshotStore(fileURL: fixture.fileURL, beforeLoad: {
                parked.fulfill()
                await gate.park()
            }))
        player = PlayerManager(audioManager: audio)
        player.clipDeclarationSwitch = { true }
        player.ultraIsEnabled = { true }
        await fulfillment(of: [parked], timeout: 2)
        let invoked = expectation(description: "clip command entered")
        var firstOutcome: ClipAddOutcome?
        let first = Task { @MainActor in
            invoked.fulfill()
            let result = try await self.player.addClipToUpNext(existing, source: src, playNext: true)
            firstOutcome = result
            return result
        }
        await fulfillment(of: [invoked], timeout: 2)
        XCTAssertNil(firstOutcome, "a parked restore cannot report an invented add outcome")
        audio.removeFromQueue(existingRow)
        let secondInvoked = expectation(description: "second clip command entered")
        let second = Task { @MainActor in
            secondInvoked.fulfill()
            return try await self.player.addClipToUpNext(incoming, source: src, playNext: false)
        }
        await fulfillment(of: [secondInvoked], timeout: 2)
        await gate.release()
        let moved = try await first.value
        let added = try await second.value
        XCTAssertEqual(moved, .movedToTop, "the first command observes the restored clip before the later removal")
        XCTAssertEqual(added, .added)
        XCTAssertEqual(audio.queue.map(\.id), ["ep-a", incoming.clipId])
    }

    func test_failedRestoreThrowsInsteadOfReportingAClipAdded() async throws {
        let fixture = try AudioPersistenceFixture()
        defer { try? fixture.cleanUp() }
        let corrupt = Data("not a queue snapshot".utf8)
        try corrupt.write(to: fixture.fileURL)
        audio = AudioManager(queueDefaults: fixture.defaults,
                             queueSnapshotStore: QueueSnapshotStore(fileURL: fixture.fileURL))
        player = PlayerManager(audioManager: audio)
        do { try await audio.awaitQueueRestoration(); XCTFail("corrupt restore must fail") } catch {}
        do {
            _ = try await player.addClipToUpNext(try moment(), source: source(), playNext: false)
            XCTFail("a failed restore must not claim a clip was added")
        } catch {}
        XCTAssertTrue(audio.queue.isEmpty)
        XCTAssertEqual(try Data(contentsOf: fixture.fileURL), corrupt)
    }

    // MARK: - The queue half

    func test_add_appendsOnce_thenReportsAlreadyQueued() async throws {
        audio.replaceQueue([episode("ep-a")])
        let src = source()
        let momentRun = try moment(), topicRun = try topic()

        let outcome1 = try await player.addClipToUpNext(momentRun, source: src, playNext: false)
        XCTAssertEqual(outcome1, .added)
        let outcome2 = try await player.addClipToUpNext(topicRun, source: src, playNext: false)
        XCTAssertEqual(outcome2, .added)
        XCTAssertEqual(audio.queue.map(\.id), ["ep-a", momentRun.clipId, topicRun.clipId], "each clip joins at the tail")
        let momentRow = audio.queue.first { $0.id == momentRun.clipId }
        XCTAssertEqual(momentRow, QueueItem.clipRow(QueueClip(run: momentRun, episodeGuid: src.episodeGuid), source: src),
                       "the row is the clip row of the run and its episode")
        XCTAssertEqual(audio.queue.first { $0.id == topicRun.clipId }?.queueClip?.parts?.count, 2, "a topic keeps its parts")

        for run in [momentRun, topicRun] {
            let outcome3 = try await player.addClipToUpNext(run, source: src, playNext: false)
            XCTAssertEqual(outcome3, .alreadyQueued, run.clipId)
        }
        XCTAssertEqual(audio.queue.map(\.id), ["ep-a", momentRun.clipId, topicRun.clipId], "a second add changes nothing")
    }

    func test_playNext_insertsAtTheHead_orMovesAnExistingRow() async throws {
        let src = source()
        let existing = try moment("ultra-moment:old")
        audio.replaceQueue([episode("ep-a"), QueueItem.clipRow(QueueClip(run: existing, episodeGuid: src.episodeGuid), source: src),
                            episode("ep-b")])

        let outcome4 = try await player.addClipToUpNext(existing, source: src, playNext: true)
        XCTAssertEqual(outcome4, .movedToTop)
        XCTAssertEqual(audio.queue.map(\.id), ["ultra-moment:old", "ep-a", "ep-b"], "an existing clip row moves; it is not copied")

        let fresh = try topic()
        let outcome5 = try await player.addClipToUpNext(fresh, source: src, playNext: true)
        XCTAssertEqual(outcome5, .added)
        XCTAssertEqual(audio.queue.map(\.id), [fresh.clipId, "ultra-moment:old", "ep-a", "ep-b"], "a new clip row goes to the head")
    }

    func test_EDGE_aClipIsNotAlreadyQueued_justBecauseItsEpisodeIs() async throws {
        let src = source(guid: "ep-1")
        let run = try moment()
        audio.replaceQueue([episode("ep-1"), episode("ep-2")])

        let outcome6 = try await player.addClipToUpNext(run, source: src, playNext: false)
        XCTAssertEqual(outcome6, .added,
                       "the episode's own row has another id than the clip's")
        XCTAssertEqual(audio.queue.map(\.id), ["ep-1", "ep-2", run.clipId])

        let other = try topic()
        let outcome7 = try await player.addClipToUpNext(other, source: src, playNext: true)
        XCTAssertEqual(outcome7, .added,
                       "Play Next on a clip never moves its episode's own row")
        XCTAssertEqual(audio.queue.map(\.id), [other.clipId, "ep-1", "ep-2", run.clipId])
    }

    // MARK: - A clip that failed plays again once it is put back in play

    /// Records nothing and plays nothing: a stand-in for the run player, so the driver's own bookkeeping is what the tests read.
    @MainActor
    private final class StubRunner: UpNextRunPlaying {
        var onUpNextEnded: ((String, UltraUpNextOutcome) -> Void)?
        func play(_ run: UltraRun, source: UltraRunSource, origin: UltraRunOrigin) {}
        func upNextSessionEnded(restoredParked: Bool) {}
    }

    /// A driver over the real player, with the clip rows of `runs` in Up Next. The first row is entered and reported failed, so the
    /// driver passes it over and goes on to the second, and so on for each run in `failing`. Returns the rows in queue order.
    private func driverAfterFailures(of runs: [UltraRun], failing: Int, source src: UltraRunSource) throws
        -> (driver: UltraUpNextDriver, runner: StubRunner, rows: [QueueItem]) {
        let rows = runs.map { QueueItem.clipRow(QueueClip(run: $0, episodeGuid: src.episodeGuid), source: src) }
        audio.replaceQueue(rows)
        player.accessibilityAnnouncer = { _ in }
        let runner = StubRunner()
        let driver = UltraUpNextDriver(host: player, runner: runner)
        player.upNextDriver = driver
        driver.enter(rows[0], .automatic(autoPlay: true))
        for row in rows.prefix(failing) { runner.onUpNextEnded?(row.id, .failed) }
        return (driver, runner, rows)
    }

    func test_aReAddOrPlayNextOfAFailedClip_clearsItsFailure_table() async throws {
        let src = source()
        let table: [(name: String, removeFirst: Bool, playNext: Bool, expected: ClipAddOutcome)] = [
            ("Add of a row still in Up Next", false, false, .alreadyQueued),
            ("Play Next of a row still in Up Next", false, true, .movedToTop),
            ("Add after the listener removed the failed row", true, false, .added),
        ]
        for row in table {
            let c1 = try moment("ultra-moment:c1"), c2 = try moment("ultra-moment:c2")
            let setup = try driverAfterFailures(of: [c1, c2], failing: 1, source: src)
            XCTAssertEqual(setup.driver.failedRowIds, [c1.clipId], "\(row.name): precondition, the first row failed")
            if row.removeFirst { audio.removeFromQueue(setup.rows[0]) }

            let outcome = try await player.addClipToUpNext(c1, source: src, playNext: row.playNext)
            XCTAssertEqual(outcome, row.expected, row.name)
            XCTAssertTrue(setup.driver.failedRowIds.isEmpty, "\(row.name): the row may play again")
        }
    }

    func test_playNextOnAClipRowItself_clearsThatRowsFailureOnly() throws {
        let src = source()
        let runs = [try moment("ultra-moment:c1"), try moment("ultra-moment:c2"), try moment("ultra-moment:c3")]
        let setup = try driverAfterFailures(of: runs, failing: 2, source: src)
        XCTAssertEqual(setup.driver.failedRowIds, [runs[0].clipId, runs[1].clipId], "precondition: two rows failed")

        player.playNextClipRow(setup.rows[1])

        XCTAssertEqual(audio.queue.map(\.id), [runs[1].clipId, runs[0].clipId, runs[2].clipId], "the row moved to the head of Up Next")
        XCTAssertEqual(setup.driver.failedRowIds, [runs[0].clipId], "its failure is forgotten, the other row's is not")
    }

    /// The Pro client the push test runs against. It counts `POST /queue/add` apart from the full queue write, and answers a pull
    /// with a version, as a Pro server does, so the pushes that follow are versioned ones.
    private actor ClipAddQueueSpy: SyncClient {
        var supportsQueueSync: Bool { true }
        var supportsSettingsSync: Bool { false }
        var syncQueueCallCount = 0
        var addToQueueCallCount = 0
        var syncedQueueItems: [QueueSyncItem] = []
        var syncedBaseVersion: Int64?
        var syncedDeclaration: QueueClipDeclaration?

        func getQueueWithVersion(declaration: QueueClipDeclaration?) async throws -> QueueSyncPullResult {
            QueueSyncPullResult(items: [], version: 10)
        }

        func syncQueue(items: [QueueSyncItem], baseVersion: Int64?, declaration: QueueClipDeclaration?) async throws -> QueueSyncResult {
            syncQueueCallCount += 1
            syncedQueueItems = items
            syncedBaseVersion = baseVersion
            syncedDeclaration = declaration
            return QueueSyncResult(items: items, droppedItems: [], version: 11)
        }

        func syncQueue(items: [QueueSyncItem]) async throws -> QueueSyncResult {
            try await syncQueue(items: items, baseVersion: nil, declaration: nil)
        }

        func getQueue() async throws -> [QueueSyncItem] { [] }

        @discardableResult
        func addToQueue(item: QueueSyncItem, addToTop: Bool) async throws -> Int? {
            addToQueueCallCount += 1
            return nil
        }

        func pushSubscriptions(add: [String], remove: [String], deviceId: String) async throws -> [URLRewrite] { [] }
        func pullSubscriptionChanges(deviceId: String, since: Int) async throws -> SubscriptionDelta {
            SubscriptionDelta(add: [], remove: [], timestamp: 0)
        }
        func uploadEpisodeActions(_ actions: [EpisodeAction]) async throws -> [URLRewrite] { [] }
        func getEpisodeActions(since: Int) async throws -> [EpisodeAction] { [] }
    }

    private final class Counter { var value = 0 }

    /// The sync state a pull and the 402 gate write to `.standard` regardless of the queue's own suite; cleared as
    /// `QueueMembershipPushTests` clears it.
    private static let syncStateKeys = [
        "proQueueSyncCompleted", "proQueueVersion", "hasCompletedInitialQueuePull",
        "proQueueReadGated", "proQueueServerVerdict", "proSettingsReadGated",
        SettingsManager.proTierAccountKey, PlayerManager.proQueueSyncServerGuidsKey,
    ]

    func test_addingAClip_triggersOneMembershipPush() async throws {
        let keys = Self.syncStateKeys
        keys.forEach { UserDefaults.standard.removeObject(forKey: $0) }
        addTeardownBlock { keys.forEach { UserDefaults.standard.removeObject(forKey: $0) } }
        let spy = ClipAddQueueSpy()
        player.setSyncClient(spy, deviceId: "test-device")
        await player.playbackSyncTask?.value
        _ = await player.syncQueueWithServer()
        let callsBefore = await spy.syncQueueCallCount
        player.installQueueMembershipPush()
        let pushScheduler = audio.onQueueMembershipChanged
        let memberships = Counter()
        audio.onQueueMembershipChanged = { memberships.value += 1; pushScheduler?() }
        let run = try moment()

        XCTAssertTrue(player.queueSyncDeclaresClips, "precondition: this sync declares clips (switch and store injected on)")
        let outcome8 = try await player.addClipToUpNext(run, source: source(), playNext: false)
        XCTAssertEqual(outcome8, .added)
        let push = try XCTUnwrap(player.queuePushTask, "adding a clip didn't schedule a queue push")
        await push.value

        XCTAssertEqual(memberships.value, 1, "one add is one membership change, so one debounced push")
        let added = await spy.addToQueueCallCount
        XCTAssertEqual(added, 0, "a clip add never calls /queue/add: the push carries it")
        let callsAfter = await spy.syncQueueCallCount
        XCTAssertEqual(callsAfter, callsBefore + 1, "one versioned, declared push carries the clip")
        let baseVersion = await spy.syncedBaseVersion
        XCTAssertEqual(baseVersion, 11, "versioned: the version the first sync's push returned")
        let declaration = await spy.syncedDeclaration
        XCTAssertEqual(declaration, .declared)
        let pushed = await spy.syncedQueueItems
        XCTAssertEqual(pushed.compactMap(\.clip), [QueueSyncClip(id: run.clipId)], "the clip travels by its clip id alone")
        XCTAssertEqual(pushed.map { QueueRowKey.of($0) }, [run.clipId])

        let outcome9 = try await player.addClipToUpNext(run, source: source(), playNext: false)
        XCTAssertEqual(outcome9, .alreadyQueued)
        XCTAssertEqual(memberships.value, 1, "an add that changes nothing is not a membership change")
        XCTAssertNil(player.queuePushTask, "and schedules no push")
    }

    // MARK: - The switch and the store

    func test_canQueueClips_isFalse_untilTheSwitchAndTheStoreAgree() {
        let rows: [(declared: Bool, ultraOn: Bool, expected: Bool)] = [
            (false, false, false),
            (true, false, false),
            (false, true, false),
            (true, true, true),
        ]
        for row in rows {
            player.clipDeclarationSwitch = { row.declared }
            player.ultraIsEnabled = { row.ultraOn }
            XCTAssertEqual(player.canQueueClips, row.expected,
                           "switch \(row.declared), store \(row.ultraOn)")
        }
    }

    func test_productionSwitch_isTheDeclarationsFlag() {
        let fresh = PlayerManager(audioManager: audio)
        XCTAssertEqual(fresh.clipDeclarationSwitch(), QueueClipDeclaration.isOn)
        fresh.ultraIsEnabled = { true }
        XCTAssertEqual(fresh.canQueueClips, QueueClipDeclaration.isOn,
                       "with the store on, the declaration alone decides: the switch is on, so the declaration alone decides whether a listener can queue a clip")
    }

    func test_productionSwitch_isDeclaredAsTheFlag_andNoProductionFileAssignsIt() throws {
        let playerSource = try code("YourPods/YourPods/State/PlayerManager.swift")
        XCTAssertTrue(playerSource.contains("@ObservationIgnoredvarclipDeclarationSwitch:()->Bool={QueueClipDeclaration.isOn}"),
                      "the default is the declaration's own flag")
        for file in try SourceScanning.swiftSources(under: ["YourPods", "YourPodsMenuBarKit"]) {
            let squeezed = String(SourceScanning.masked(file.text)).filter { !$0.isWhitespace }
            XCTAssertFalse(squeezed.contains("clipDeclarationSwitch="),
                           "\(file.path) assigns the switch: production never does, a test injects")
        }
    }

    // MARK: - What is announced

    func test_theAnnouncement_isAddedForAnAddOrAMove_andAlreadyQueuedForANoOp() {
        XCTAssertEqual(UltraClipQueueCopy.announcement(for: .added), "Added to Up Next")
        XCTAssertEqual(UltraClipQueueCopy.announcement(for: .movedToTop), "Added to Up Next")
        XCTAssertEqual(UltraClipQueueCopy.announcement(for: .alreadyQueued), "Already in Up Next")
    }

    // MARK: - The view (read from source)

    private static let menuPath = "YourPods/YourPods/Views/Ultra/UltraClipQueueMenu.swift"
    private static let momentsPath = "YourPods/YourPods/Views/Ultra/UltraMomentsView.swift"
    private static let topicsPath = "YourPods/YourPods/Views/Ultra/UltraTopicsView.swift"

    /// Code with its string literals kept (comments blanked) and whitespace removed.
    private func code(_ path: String) throws -> String {
        let url = SourceScanning.repoRoot(from: #filePath).appendingPathComponent(path)
        let text = try String(contentsOf: url, encoding: .utf8)
        return String(SourceScanning.masked(text, keepStrings: true)).filter { !$0.isWhitespace }
    }

    /// The text of `text` from the first `from` to the first `upTo` after it (or the end, when `upTo` is nil).
    private func stretch(_ text: String, from: String, upTo: String? = nil) throws -> String {
        let start = try XCTUnwrap(text.range(of: from), "`\(from)` is gone")
        guard let upTo else { return String(text[start.lowerBound...]) }
        let end = try XCTUnwrap(text[start.upperBound...].range(of: upTo), "no `\(upTo)` after `\(from)`")
        return String(text[start.lowerBound..<end.lowerBound])
    }

    /// The menu is drawn while the run, the source and the DECLARATION switch hold. The store's half is the disabled gate, so a
    /// listener whose store is off sees a greyed control, not a missing one.
    func test_theMenu_isDrawnOnlyWhileTheRunTheSourceAndTheDeclarationSwitchHold() throws {
        let text = try code(Self.menuPath)
        let gate = try stretch(text, from: "varbody:someView{", upTo: "Menu{")

        XCTAssertTrue(gate.contains("letrun,letsource,playerManager.clipDeclarationSwitch()"),
                      "the drawn gate: a run, a source and the declaration switch")
        XCTAssertFalse(gate.contains("canQueueClips"), "the store's half is the disabled gate, not the drawn one")
    }

    /// A showcase podcast's results read by an account without Ultra are read-only: no "+" is drawn there at all. The store's
    /// half of the gate is unchanged: an account with Ultra whose store goes off still sees a greyed control.
    func test_theMenu_drawsNothing_onAShowcasePageReadWithoutUltra() throws {
        let text = try code(Self.menuPath)
        XCTAssertTrue(text.contains("@Environment(\\.ultraShowcaseReadOnly)privatevarshowcaseReadOnly"),
                      "the menu reads the read-only mark the results slot sets")
        let gate = try stretch(text, from: "varbody:someView{", upTo: "Menu{")
        XCTAssertTrue(gate.contains("!showcaseReadOnly"), "the drawn gate leaves the menu out on a read-only showcase page")
    }

    /// The markers of the menu's Add to Playlist entry (saved lists): the item, its VoiceOver action and the handler call.
    private static let playlistMarkers = [#"Label("AddtoPlaylist…""#, #"Button("AddtoPlaylist")"#, "addToPlaylist(run,source)"]

    /// The playlist markers found in `body` (squeezed code) outside the braces of the `if` whose condition holds `!showcaseReadOnly`.
    /// Every marker is outside when no such `if` is there.
    private func playlistMarkersOutsideTheReadOnlyGate(_ body: String) -> [String] {
        var outside = body
        if let condition = body.range(of: "!showcaseReadOnly{") {
            let open = body.index(before: condition.upperBound)
            var depth = 0
            var index = open
            while index < body.endIndex {
                if body[index] == "{" { depth += 1 }
                if body[index] == "}" {
                    depth -= 1
                    if depth == 0 { break }
                }
                index = body.index(after: index)
            }
            let close = index < body.endIndex ? body.index(after: index) : body.endIndex
            outside = String(body[..<open]) + String(body[close...])
        }
        return Self.playlistMarkers.filter { outside.contains($0) }
    }

    /// Read-only means no playlist add either: main's Add to Playlist item (saved lists) sits inside the same `!showcaseReadOnly` gate as
    /// Add to Queue and Play Next, so an account without Ultra gets none of the three on a showcase podcast's results.
    func test_theMenusAddToPlaylist_isInsideTheReadOnlyGate() throws {
        let text = try code(Self.menuPath)
        let body = try stretch(text, from: "varbody:someView{", upTo: "privatefuncadd(")
        for marker in Self.playlistMarkers {
            XCTAssertTrue(body.contains(marker), "control: the body still draws `\(marker)`")
        }
        XCTAssertEqual(playlistMarkersOutsideTheReadOnlyGate(body), [], "Add to Playlist is reachable outside the read-only gate")

        // Planted negatives: the same check flags a playlist item drawn in its own block beside the gated menu, and a body with no gate.
        let besideTheGate = #"ifletrun,letsource,playerManager.clipDeclarationSwitch(),!showcaseReadOnly{Menu{Button{add(run,source,playNext:false)}}}"#
            + #"ifletrun,letsource,savedListLibrary!=nil{Button{addToPlaylist(run,source)}label:{Label("AddtoPlaylist…",systemImage:"text.badge.plus")}}"#
        XCTAssertEqual(playlistMarkersOutsideTheReadOnlyGate(besideTheGate), [#"Label("AddtoPlaylist…""#, "addToPlaylist(run,source)"],
                       "planted: an item beside the gated menu is flagged")
        let noGate = #"ifletrun,letsource,playerManager.clipDeclarationSwitch(){Menu{Button("AddtoPlaylist"){addToPlaylist(run,source)}}}"#
        XCTAssertEqual(playlistMarkersOutsideTheReadOnlyGate(noGate), [#"Button("AddtoPlaylist")"#, "addToPlaylist(run,source)"],
                       "planted: a menu with no read-only gate is flagged")
    }

    func test_theMenu_isDisabledWhileTheStoreIsOff() throws {
        let text = try code(Self.menuPath)
        let afterMenu = try stretch(text, from: "Menu{")

        XCTAssertTrue(afterMenu.contains(".disabled(!playerManager.canQueueClips)"),
                      "the control is disabled while the store is disabled")
    }

    func test_theMenu_offersAddToQueueAndPlayNext_asItemsAndAsVoiceOverActions() throws {
        let text = try code(Self.menuPath)

        XCTAssertTrue(text.contains(#"Button{add(run,source,playNext:false)}label:{Label("AddtoQueue",systemImage:"text.append")}"#))
        XCTAssertTrue(text.contains(#"Button{add(run,source,playNext:true)}label:{Label("PlayNext",systemImage:"text.insert")}"#))
        XCTAssertTrue(text.contains(#".accessibilityAction(named:"AddtoQueue"){add(run,source,playNext:false)}"#))
        XCTAssertTrue(text.contains(#".accessibilityAction(named:"PlayNext"){add(run,source,playNext:true)}"#))
    }

    func test_theMenu_showsACheckmarkFromTheQueue_andSpeaksItsLabelAndValue() throws {
        let text = try code(Self.menuPath)

        XCTAssertTrue(text.contains("letqueued=playerManager.queue.contains{$0.id==run.clipId}"),
                      "the checkmark is derived from the queue, once per body")
        XCTAssertTrue(text.contains(#"Image(systemName:queued?"checkmark.circle":"plus.circle")"#))
        XCTAssertTrue(text.contains(#".accessibilityLabel("queue.clip.addMenu")"#))
        XCTAssertTrue(text.contains(#".accessibilityValue(queued?"queue.clip.queuedValue":"")"#),
                      "a bare-literal ternary, so the value is translated")
    }

    func test_theMenu_addsThroughThePlayer_andAnnouncesTheOutcome() throws {
        let add = try stretch(try code(Self.menuPath), from: "funcadd(")

        XCTAssertTrue(add.contains("letoutcome=tryawaitplayerManager.addClipToUpNext(run,source:source,playNext:playNext)"))
        XCTAssertTrue(add.contains("AccessibilityNotification.Announcement(UltraClipQueueCopy.announcement(for:outcome)).post()"))
    }

    /// A VoiceOver action on a disabled control may still reach the handler, so `add` refuses on its own when the store is off.
    func test_theMenu_ignoresAnAdd_whileTheControlIsDisabled() throws {
        let add = try stretch(try code(Self.menuPath), from: "funcadd(")
        let gate = try XCTUnwrap(add.range(of: "guardplayerManager.canQueueClipselse{"), "`add` no longer guards on canQueueClips")
        let call = try XCTUnwrap(add.range(of: "playerManager.addClipToUpNext("))

        XCTAssertLessThan(gate.lowerBound, call.lowerBound, "the guard comes before the add")
        let refusal = try stretch(add, from: "guardplayerManager.canQueueClipselse{", upTo: "}")
        XCTAssertTrue(refusal.contains("⟦CLIPROW⟧"), "and a refused add is logged with the clip-row marker")
        XCTAssertTrue(refusal.contains("return"), "and does nothing else")
    }

    func test_theMenu_isAPullDownOnTheMac() throws {
        let text = try code(Self.menuPath)
        // The helper is shared with the Translate bar's menu, so it lives beside the other Mac-safe modifiers.
        let helper = try code("YourPods/YourPods/Utils/PlatformCompat.swift")

        XCTAssertTrue(helper.contains("funcpullDownOnMac()->someView{#ifos(macOS)self.menuStyle(.borderlessButton)"),
                      "a Mac menu with an icon label draws a bezel without the borderless style")
        XCTAssertTrue(text.contains(".pullDownOnMac()"), "and the menu applies it")
        XCTAssertFalse(text.contains("funcpullDownOnMac()"), "and does not carry a copy of it")
    }

    func test_theMomentRow_andTheTopicRow_drawTheMenu() throws {
        let momentRow = try stretch(try code(Self.momentsPath), from: "structUltraMomentRow:View")
        XCTAssertTrue(momentRow.contains("UltraClipQueueMenu(run:UltraRun(moment:moment),source:UltraRunSource(episode:episode,measuredDurationSec:measuredDurationSec))"))

        let topicRow = try stretch(try code(Self.topicsPath), from: "structUltraTopicRow:View", upTo: "structUltraTopicsNoticeView")
        XCTAssertTrue(topicRow.contains("UltraClipQueueMenu(run:UltraRun(topic:topic),source:UltraRunSource(episode:episode,measuredDurationSec:measuredDurationSec))"))
    }
}
