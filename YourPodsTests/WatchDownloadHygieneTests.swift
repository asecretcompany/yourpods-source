// YourPodsTests/WatchDownloadHygieneTests.swift
import XCTest
@testable import YourPods

final class WatchDownloadHygieneTests: XCTestCase {

    func test_filename_isDeterministic() {
        let longId = String(repeating: "https://example.com/very/long/guid?", count: 6)
        XCTAssertEqual(WatchDownloadHygiene.filename(forEpisodeId: longId),
                       WatchDownloadHygiene.filename(forEpisodeId: longId))
    }

    func test_filename_shortId_staysHumanReadable() {
        // Short ids keep the legacy sanitized form so existing files stay reachable.
        XCTAssertEqual(WatchDownloadHygiene.filename(forEpisodeId: "abc/123"), "abc_123.mp3")
    }

    func test_filename_longId_isHashedAndBounded() {
        let longId = String(repeating: "x", count: 200)
        let name = WatchDownloadHygiene.filename(forEpisodeId: longId)
        XCTAssertTrue(name.hasPrefix("episode_"))
        XCTAssertTrue(name.hasSuffix(".mp3"))
        XCTAssertLessThan(name.count, 90)
    }

    func test_orphans_returnsUnreferencedFilesOnly() {
        let orphans = WatchDownloadHygiene.orphans(
            existingFiles: ["a.mp3", "b.mp3", "keep.mp3"],
            referenced: ["keep.mp3"])
        XCTAssertEqual(Set(orphans), ["a.mp3", "b.mp3"])
    }

    func test_orphans_neverDeletesNonAudioFiles() {
        // EDGE: the Documents dir also holds the diagnostic log and defaults artifacts.
        let orphans = WatchDownloadHygiene.orphans(
            existingFiles: ["notes.txt", "a.mp3"], referenced: [])
        XCTAssertEqual(orphans, ["a.mp3"])
    }

    // MARK: - A failed response is never kept as the episode

    /// The watch moved whatever a download returned into Documents — a 401, 404 or 503
    /// error page included — recorded it, and then played that file instead of streaming,
    /// for good. iOS declines a non-2xx response in `DownloadManager.handleDownloadCompleted`;
    /// the watch now does too.
    func test_acceptsDownloadResponse() {
        let url = URL(string: "https://cdn.example.com/ep.mp3")!
        func http(_ status: Int) -> HTTPURLResponse { HTTPURLResponse(url: url, statusCode: status, httpVersion: nil, headerFields: nil)! }
        let rows: [(name: String, response: URLResponse?, accepted: Bool)] = [
            ("200", http(200), true),
            ("206 partial content", http(206), true),
            ("401", http(401), false),
            ("404", http(404), false),
            ("503", http(503), false),
            ("no response (a file URL, or the system withheld it)", nil, true),
            ("a non-HTTP response", URLResponse(url: url, mimeType: nil, expectedContentLength: 0, textEncodingName: nil), true),
        ]
        for row in rows {
            XCTAssertEqual(WatchDownloadHygiene.acceptsDownloadResponse(row.response), row.accepted, row.name)
        }
    }

    // MARK: - A download that finished while the app was not running is linked on the next load

    private func episode(_ id: String, localPath: String? = nil) -> WatchEpisode {
        WatchEpisode(id: id, title: "T-\(id)", album: "A", artist: "Ar", duration: 100,
                     localPath: localPath, streamUrl: "https://example.com/\(id).mp3", artUri: nil,
                     isAvailableOnPhone: false, chapters: nil, position: 12)
    }

    /// A headless relaunch finishes the download with no list loaded, so nothing was linked and
    /// `saved_episodes` kept `localPath == nil`. The file is on disk under a name derived from the
    /// id, so the next load can find it again.
    func test_relink_fillsAMissingLocalPath_whenTheDeterministicFileIsOnDisk() {
        let longId = String(repeating: "https://example.com/guid/", count: 8)   // hashed filename
        let rows: [(name: String, id: String)] = [("short id", "ep-1"), ("id with separators", "https://x.com/a?b=c"), ("long id", longId)]
        for row in rows {
            let file = WatchDownloadHygiene.filename(forEpisodeId: row.id)
            let result = WatchDownloadHygiene.relink([episode(row.id)], downloadedFiles: [file, "unrelated.mp3"])
            XCTAssertEqual(result.episodes.first?.localPath, file, row.name)
            XCTAssertTrue(result.changed, row.name)
        }
    }

    func test_relink_keepsTheRestOfTheEpisodeAndTheOrder() {
        let file = WatchDownloadHygiene.filename(forEpisodeId: "b")
        let result = WatchDownloadHygiene.relink([episode("a"), episode("b"), episode("c")], downloadedFiles: [file])
        XCTAssertEqual(result.episodes.map(\.id), ["a", "b", "c"])
        XCTAssertEqual(result.episodes.map(\.localPath), [nil, file, nil])
        XCTAssertEqual(result.episodes[1].position, 12, "only localPath changes")
        XCTAssertEqual(result.episodes[1].title, "T-b")
    }

    func test_relink_neverOverwritesAnExistingLocalPath_fromTheFileScan() {
        // EDGE: a file the iPhone transferred is stored under its own name, not the deterministic one.
        let file = WatchDownloadHygiene.filename(forEpisodeId: "ep-1")
        let result = WatchDownloadHygiene.relink([episode("ep-1", localPath: "from-phone.mp3")], downloadedFiles: [file])
        XCTAssertEqual(result.episodes.first?.localPath, "from-phone.mp3")
        XCTAssertFalse(result.changed)
    }

    func test_relink_leavesAnEpisodeWithNoFileUnlinked() {
        let result = WatchDownloadHygiene.relink([episode("ep-1")], downloadedFiles: ["other.mp3"])
        XCTAssertNil(result.episodes.first?.localPath)
        XCTAssertFalse(result.changed)
        XCTAssertFalse(WatchDownloadHygiene.relink([], downloadedFiles: ["other.mp3"]).changed)
    }

    /// A completion that lands in the same process before the saved lists have loaded is held and
    /// applied by the load. It is the download that just finished, so it replaces an older path.
    func test_relink_appliesAHeldCompletion_overAnOlderPath_andWithoutAFileListing() {
        let result = WatchDownloadHygiene.relink(
            [episode("ep-1", localPath: "old.mp3"), episode("ep-2")],
            downloadedFiles: [], pending: ["ep-1": "ep-1.mp3", "ep-2": "ep-2.mp3", "not-here": "x.mp3"])
        XCTAssertEqual(result.episodes.map(\.localPath), ["ep-1.mp3", "ep-2.mp3"])
        XCTAssertTrue(result.changed)
    }

    /// Scenario: the replayed queue holds an episode the saved list never had (it came in through the
    /// iPhone's context), and its download finished in this process before the load. The merge cannot
    /// know the path, so the held completion has to be applied to the merged list.
    func test_scenario_aHeldCompletion_reachesAnEpisodeThatOnlyTheReplayedQueueHas() {
        let queue: [[String: Any]] = [[
            "id": "new-1", "title": "T", "album": "A", "artist": "Ar", "duration": 100, "position": 0,
            "isAvailableOnPhone": false, "autoDownload": true, "url": "https://example.com/new-1.mp3",
        ]]
        let merged = WatchQueueMerger.merge(rawQueue: queue, existing: [episode("saved-only")])
        XCTAssertEqual(merged.map(\.id), ["new-1"])
        XCTAssertNil(merged.first?.localPath, "the merge has nothing to take a path from")

        let result = WatchDownloadHygiene.relink(merged, downloadedFiles: [], pending: ["new-1": "new-1.mp3"])

        XCTAssertEqual(result.episodes.first?.localPath, "new-1.mp3")
        XCTAssertTrue(result.changed)
    }

    /// The watch has no test target, so these pin the wiring (source scans, not behavior): the
    /// session manager holds a completion until the saved lists are loaded, and the load relinks.
    func test_watchSessionManager_holdsACompletionUntilTheListsLoad_andTheLoadRelinks() throws {
        var root = URL(fileURLWithPath: #filePath)
        root.deleteLastPathComponent()
        root.deleteLastPathComponent()
        let source = try String(contentsOf: root.appendingPathComponent("YourPodsWatch/WatchSessionManager.swift"), encoding: .utf8)

        let link = try XCTUnwrap(source.range(of: "private func updateEpisodeLocalPath("))
        let linkBody = String(source[link.upperBound...].prefix(1_200))
        XCTAssertTrue(linkBody.contains("let listsLoaded = persistedDataLoaded"))
        XCTAssertTrue(linkBody.contains("pendingDownloadLinks[episodeId] = localPath"),
                      "a completion before the lists load must be held for the load")
        XCTAssertTrue(linkBody.contains("if listsLoaded { saveEpisodes() }"),
                      "half-empty in-memory lists must not be saved over the real ones")

        let load = try XCTUnwrap(source.range(of: "func loadPersistedData()"))
        let loadBody = String(source[load.upperBound...].prefix(3_000))
        XCTAssertTrue(loadBody.contains("Self.downloadedFilenames()"), "the load lists the downloaded files off the main queue")
        XCTAssertEqual(loadBody.components(separatedBy: "WatchDownloadHygiene.relink(").count - 1, 2,
                       "the load relinks both the saved queue and the saved recent list")
        // The replayed queue can hold an episode the saved list lacks; a completion held for the load must reach it
        // before auto-downloads and the orphan GC look at the list.
        XCTAssertTrue(loadBody.contains("self.handleQueueUpdate(heldQueue, linking: (downloadedFiles, pending))"))
        let handle = try XCTUnwrap(source.range(of: "private func handleQueueUpdate("))
        let handleBody = String(source[handle.upperBound...].prefix(2_000))
        let relink = try XCTUnwrap(handleBody.range(of: "WatchDownloadHygiene.relink(newEpisodes"))
        XCTAssertLessThan(relink.lowerBound, try XCTUnwrap(handleBody.range(of: "self.episodes = newEpisodes")).lowerBound)

        // Rows rebuilt from the iPhone's reply or a feed read start with no localPath: all three builders relink.
        XCTAssertEqual(source.components(separatedBy: "withKnownDownloads(").count - 1, 4,
                       "one definition and three callers: the library reply, the feed check and the recent list")
    }

    /// The watch has no test target, so this pins the wiring: the download delegate asks
    /// before it moves the file.
    func test_watchDownloadDelegate_checksTheResponse_beforeKeepingTheFile() throws {
        var root = URL(fileURLWithPath: #filePath)
        root.deleteLastPathComponent()
        root.deleteLastPathComponent()
        let source = try String(contentsOf: root.appendingPathComponent("YourPodsWatch/WatchSessionManager.swift"), encoding: .utf8)
        let start = try XCTUnwrap(source.range(of: "didFinishDownloadingTo location: URL)"))
        let body = String(source[start.upperBound...].prefix(4_000))
        let check = try XCTUnwrap(body.range(of: "WatchDownloadHygiene.acceptsDownloadResponse(downloadTask.response)"),
                                  "the delegate must check the response")
        let move = try XCTUnwrap(body.range(of: "moveItem(at: location"))
        XCTAssertLessThan(check.lowerBound, move.lowerBound, "the check must come before the file is kept")
    }

    // MARK: - Auto-download failure memory

    func test_shouldStartAutoDownload_skipsAnEpisodeThatFailedThisSession() {
        // name, local, active, completed, failed, awaitingPhone, queued, expected
        let rows: [(String, Bool, Bool, Bool, Bool, Bool, Bool, Bool)] = [
            ("new episode starts", false, false, false, false, false, false, true),
            ("already on the watch", true, false, false, false, false, false, false),
            ("already downloading", false, true, false, false, false, false, false),
            ("finished this session", false, false, true, false, false, false, false),
            ("failed this session: not retried on every push", false, false, false, true, false, false, false),
            ("the iPhone is sending its file: no second download", false, false, false, false, true, false, false),
            ("waiting its turn in the download queue: not asked for again on every push", false, false, false, false, false, true, false),
        ]
        for (name, local, active, completed, failed, awaitingPhone, queued, expected) in rows {
            XCTAssertEqual(WatchDownloadHygiene.shouldStartAutoDownload(hasLocalFile: local, isActive: active,
                           completedThisSession: completed, failedThisSession: failed,
                           awaitingPhone: awaitingPhone, queued: queued), expected, name)
        }
    }

    /// Once the iPhone's logins land, a "needs your iPhone" failure may succeed with the Watch's own login,
    /// so it is forgotten and the next queue push retries it. Any other failure stays until a tap.
    func test_failuresAfterLoginsArrive_forgetsOnlyNeedsPhone() {
        let rows: [(String, [String: WatchAuthPolicy.DownloadFailure], [String: WatchAuthPolicy.DownloadFailure])] = [
            ("needs-iPhone failures are forgotten, plain failures stay",
             ["a": .needsPhone, "b": .failed, "c": .needsPhone], ["b": .failed]),
            ("only plain failures: nothing changes", ["b": .failed], ["b": .failed]),
            ("only needs-iPhone failures: all forgotten", ["a": .needsPhone], [:]),
            ("EDGE: no failures", [:], [:]),
        ]
        for (name, failures, expected) in rows {
            XCTAssertEqual(WatchDownloadHygiene.failuresAfterLoginsArrive(failures), expected, name)
        }
    }

    func test_watchAutoDownloads_consultTheFailureMemory() throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        let source = try String(contentsOf: root.appendingPathComponent("YourPodsWatch/WatchSessionManager.swift"), encoding: .utf8)
        let body = try XCTUnwrap(MainActorLibraryTraversalGuardTests.functionBody(named: "processAutoDownloads", in: source))
        XCTAssertTrue(body.contains("WatchDownloadHygiene.shouldStartAutoDownload("))
        XCTAssertTrue(body.contains("failedDownloads"))
    }

    // MARK: - Low battery

    func test_batteryTooLowForDownload_table() {
        let rows: [(name: String, level: Float, charging: Bool, expected: Bool)] = [
            ("under 10 %, on battery", 0.05, false, true),
            ("under 10 %, charging", 0.05, true, false),
            ("just under 10 %, on battery", 0.099, false, true),
            ("10 % exactly", 0.10, false, false),
            ("half full, on battery", 0.5, false, false),
            ("half full, charging", 0.5, true, false),
            ("EDGE: unknown level (monitoring off)", -1, false, false),
            ("EDGE: empty and charging", 0, true, false),
        ]
        for row in rows {
            XCTAssertEqual(WatchDownloadHygiene.batteryTooLowForDownload(level: row.level, charging: row.charging),
                           row.expected, row.name)
        }
    }

    func test_batterySkipFailure_isVisibleOnlyForTheListenersOwnTap() {
        XCTAssertEqual(WatchDownloadHygiene.batterySkipFailure(userOrigin: true), .failed,
                       "a tap that downloads nothing reads Couldn't download, which a tap retries")
        XCTAssertNil(WatchDownloadHygiene.batterySkipFailure(userOrigin: false),
                     "a queue auto-download is retried by the next queue push, so it records nothing")
    }

    // MARK: - Progress publishing

    func test_publishesProgress_onlyWhenTheRoundedPercentChanges_table() {
        let rows: [(name: String, previous: Double?, new: Double, expected: Bool)] = [
            ("the first progress of a download", nil, 0, true),
            ("the first progress, already partway", nil, 0.42, true),
            ("a chunk inside the same rounded percent", 0.421, 0.4249, false),
            ("the same value again", 0.5, 0.5, false),
            ("the next rounded percent", 0.424, 0.426, true),
            ("a jump of several percent", 0.10, 0.25, true),
            ("the last percent", 0.98, 1.0, true),
            ("EDGE: a restart from zero", 0.5, 0, true),
            ("EDGE: still rounding to zero percent", 0.001, 0.004, false),
        ]
        for row in rows {
            XCTAssertEqual(WatchDownloadHygiene.publishesProgress(previous: row.previous, new: row.new), row.expected,
                           row.name)
        }
    }

    // MARK: - What the listener sees

    /// Precedence, first match wins: a local file, then progress, then awaiting the iPhone, then the failure.
    func test_rowState_precedence_table() {
        let rows: [(name: String, local: Bool, progress: Double?, awaiting: Bool,
                    failure: WatchAuthPolicy.DownloadFailure?, expected: WatchDownloadHygiene.RowState)] = [
            ("a local file wins over everything", true, 0.5, true, .failed, .downloaded),
            ("progress wins over awaiting the iPhone and a failure", false, 0.5, true, .failed, .downloading(0.5)),
            ("awaiting the iPhone wins over a failure", false, nil, true, .failed, .fromPhone),
            ("a login the Watch lacks", false, nil, false, .needsPhone, .needsPhone),
            ("any other failure", false, nil, false, .failed, .failed),
            ("nothing at all", false, nil, false, nil, .notDownloaded),
            ("EDGE: zero progress is still progress", false, 0, false, nil, .downloading(0)),
            ("EDGE: a local file with nothing else", true, nil, false, nil, .downloaded),
        ]
        for row in rows {
            XCTAssertEqual(WatchDownloadHygiene.rowState(hasLocalFile: row.local, progress: row.progress,
                                                         awaitingPhone: row.awaiting, failure: row.failure),
                           row.expected, row.name)
        }
    }

    /// The up-to-10-second ask of the iPhone, and a download waiting its turn behind another,
    /// each read as a download just started, so a tap is never followed by a silent screen.
    func test_displayedProgress_showsAWaitAsZero_andNeverHidesRealProgress() {
        let rows: [(name: String, real: Double?, asking: Bool, queued: Bool, expected: Double?)] = [
            ("asking, nothing downloading yet", nil, true, false, 0),
            ("asking while a Watch download reports progress", 0.4, true, false, 0.4),
            ("waiting its turn in the download queue", nil, false, true, 0),
            ("queued with real progress (it started): the progress wins", 0.4, false, true, 0.4),
            ("not asking, nothing downloading", nil, false, false, nil),
            ("not asking, a Watch download running", 0.7, false, false, 0.7),
            ("EDGE: a download at zero stays zero", 0, false, false, 0),
        ]
        for row in rows {
            XCTAssertEqual(WatchDownloadHygiene.displayedProgress(real: row.real, askInFlight: row.asking, queued: row.queued),
                           row.expected, row.name)
        }
    }

    func test_scenario_aTapShowsDownloadingAtOnce_thenFromPhone_thenTheFile() {
        func state(local: Bool = false, real: Double? = nil, asking: Bool = false, queued: Bool = false,
                   awaiting: Bool = false,
                   failure: WatchAuthPolicy.DownloadFailure? = nil) -> WatchDownloadHygiene.RowState {
            WatchDownloadHygiene.rowState(
                hasLocalFile: local,
                progress: WatchDownloadHygiene.displayedProgress(real: real, askInFlight: asking, queued: queued),
                awaitingPhone: awaiting, failure: failure)
        }
        XCTAssertEqual(state(asking: true), .downloading(0), "the ask is out: the row already shows a download")
        XCTAssertEqual(state(queued: true), .downloading(0), "waiting behind another download: the row still shows one")
        XCTAssertEqual(state(awaiting: true), .fromPhone, "the iPhone said it is sending the file")
        XCTAssertEqual(state(local: true), .downloaded, "the file landed")
        XCTAssertEqual(state(failure: .failed), .failed, "the ask settled into a failed Watch download")
    }

    /// The text of one `case` of a `switch` in `code`: from `case <name>:` to the next `case`, or to `default`.
    private static func caseBody(_ name: String, in code: String) -> String? {
        guard let start = code.range(of: "case \(name):") else { return nil }
        let rest = code[start.upperBound...]
        let end = [rest.range(of: "\n        case ")?.lowerBound, rest.range(of: "\n            case ")?.lowerBound,
                   rest.range(of: "default:")?.lowerBound].compactMap { $0 }.min() ?? rest.endIndex
        return String(rest[..<end])
    }

    /// Every waiting state has an exit. "From iPhone" has a Cancel, which also tells the iPhone to stop;
    /// "Needs your iPhone" is a retry, which asks the iPhone first, and carries the retry hint. Both players wire them,
    /// and the Library list's swipe offers Cancel while the iPhone sends.
    func test_waitingStates_eachHaveAnExit() throws {
        typealias Scan = MainActorLibraryTraversalGuardTests
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        func source(_ path: String) throws -> String {
            try String(contentsOf: root.appendingPathComponent(path), encoding: .utf8)
        }
        let views = try source("YourPodsWatch/WatchDownloadStateViews.swift")
        let control = try XCTUnwrap(Scan.blockBody(openedByLineContaining: "struct WatchDownloadStateControl", in: views))
        XCTAssertTrue(Scan.squeezedCode(of: control).contains("letcancel:()->Void"), "the control takes a cancel")
        let fromPhone = Scan.squeezedCode(of: try XCTUnwrap(Self.caseBody(".fromPhone", in: control)))
        XCTAssertTrue(fromPhone.contains("Button(action:cancel)"), "From iPhone has a Cancel")
        XCTAssertTrue(fromPhone.contains("Label(\"Cancel\",systemImage:\"xmark.circle\")"),
                      "with the players' existing Cancel wording, which the Watch catalog already translates")
        let needsPhone = Scan.squeezedCode(of: try XCTUnwrap(Self.caseBody(".needsPhone", in: control)))
        XCTAssertTrue(needsPhone.contains("retryButton(WatchDownloadCopy.needsPhone,"),
                      "Needs your iPhone is a retry")
        let failed = Scan.squeezedCode(of: try XCTUnwrap(Self.caseBody(".failed", in: control)))
        XCTAssertTrue(failed.contains("retryButton(WatchDownloadCopy.failed,"), "Couldn't download stays a retry")
        let retry = Scan.squeezedCode(of: try XCTUnwrap(Scan.functionBody(named: "retryButton", in: control)))
        XCTAssertTrue(retry.contains("Button(action:retry)"))
        XCTAssertTrue(retry.contains("accessibilityHint(String(localized:\"a11y.watch.download.retry.hint\""),
                      "both retries carry the existing retry hint")

        for player in ["PlayerView", "RemotePlayerView"] {
            let text = Scan.squeezedCode(of: try source("YourPodsWatch/\(player).swift"))
            XCTAssertTrue(text.contains(
                "WatchDownloadStateControl(state:downloadState,retry:{sessionManager.downloadOnWatch(episode:episode)},cancel:{sessionManager.cancelOnWatchDownload(episodeId:episode.id)})"),
                          "\(player): a retry asks the iPhone first; a cancel tells it to stop")
        }

        let list = try source("YourPodsWatch/WatchPodcastEpisodesView.swift")
        let swipe = Scan.squeezedCode(of: try XCTUnwrap(Scan.blockBody(openedByLineContaining: ".swipeActions(edge: .trailing)", in: list)))
        XCTAssertTrue(swipe.contains(
            "elseifdownloadState==.fromPhone{Button{sessionManager.cancelOnWatchDownload(episodeId:episode.id)}label:{Label(\"Cancel\",systemImage:\"xmark.circle\")}"),
                      "the Library list offers Cancel while the iPhone sends")
        let offers = Scan.squeezedCode(of: try XCTUnwrap(Scan.functionBody(named: "offersDownload", in: list)))
        XCTAssertTrue(offers.contains("case.notDownloaded,.needsPhone,.failed:returntrue"),
                      "a needs-iPhone episode is retried by the swipe's Download, which asks the iPhone first")
    }

    /// The Library list's progress ring also stands for the ask of the iPhone and a download waiting its turn.
    /// VoiceOver says what it is, with the queue row's existing word.
    func test_libraryProgressRing_isSpoken() throws {
        typealias Scan = MainActorLibraryTraversalGuardTests
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        let list = try String(contentsOf: root.appendingPathComponent("YourPodsWatch/WatchPodcastEpisodesView.swift"),
                              encoding: .utf8)
        let status = try XCTUnwrap(Scan.functionBody(named: "episodeStatusView", in: list))
        let ring = Scan.squeezedCode(of: try XCTUnwrap(Self.caseBody(".downloading(let progress)", in: status)))
        XCTAssertTrue(ring.contains(".accessibilityElement(children:.ignore)"), "the ring is one element")
        XCTAssertTrue(ring.contains(".accessibilityLabel(String(localized:\"a11y.watch.queueRow.downloading\""),
                      "spoken with the queue row's existing, translated word")
    }

    /// Every screen that offers a download asks the one helper, so none of them can drift from the table above, and the
    /// helper feeds the in-flight asks of the iPhone through the pure mapping that the table pins.
    func test_everyDownloadScreen_readsTheOneRowState() throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        func source(_ path: String) throws -> String {
            try String(contentsOf: root.appendingPathComponent(path), encoding: .utf8)
        }
        for screen in ["PlayerView", "RemotePlayerView", "WatchPodcastEpisodesView", "ContentView"] {
            let text = try source("YourPodsWatch/\(screen).swift")
            XCTAssertTrue(text.contains("downloadRowState(for:"), "\(screen) must switch over the row state")
            XCTAssertTrue(text.contains("@ObservedObject private var downloadManager"),
                          "\(screen) must observe the download manager: failures and phone transfers publish there")
        }
        let manager = try source("YourPodsWatch/WatchSessionManager.swift")
        let helper = try XCTUnwrap(MainActorLibraryTraversalGuardTests.functionBody(named: "downloadRowState", in: manager))
        XCTAssertTrue(helper.contains("WatchDownloadHygiene.rowState("))
        XCTAssertTrue(helper.contains("WatchDownloadHygiene.displayedProgress("))
        XCTAssertTrue(helper.contains("isAskingPhone(episodeId:"), "the ask in flight is an input to the row")
        XCTAssertTrue(helper.contains("downloadManager.isQueued(episodeId:"), "a download waiting its turn is an input to the row")
        XCTAssertTrue(manager.contains("@Published private var phoneRequestsInFlight"),
                      "the views redraw when an ask starts or settles")
    }
}
