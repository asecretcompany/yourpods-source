import XCTest
@testable import YourPods

/// The pure decisions behind "the iPhone's file first": what the iPhone answers, what the Watch
/// makes of the answer, and which pending transfers the Watch keeps.
final class WatchPhoneTransferTests: XCTestCase {

    // MARK: - The Watch reads the iPhone's answer

    /// Review Focus 1: an iPhone build older than this change answers every unknown command `["status": "ok"]` at once.
    /// Only `"transferring"` waits for a file; anything else, an error or a timeout downloads on the Watch.
    func test_replyDecision_onlyTransferringWaits_table() {
        let rows: [(name: String, reply: [String: Any]?, expected: WatchPhoneTransfer.ReplyDecision)] = [
            ("the iPhone is sending its file", ["status": "transferring"], .awaitPhone),
            ("an old iPhone answers every unknown command ok", ["status": "ok"], .downloadOnWatch),
            ("the iPhone hasn't downloaded it", ["status": "unavailable"], .downloadOnWatch),
            ("Sync to Apple Watch is off", ["status": "disabled"], .downloadOnWatch),
            ("the iPhone's service was gone", ["status": "gone"], .downloadOnWatch),
            ("EDGE: no status", [:], .downloadOnWatch),
            ("an error or no reply in time", nil, .downloadOnWatch),
        ]
        for row in rows {
            XCTAssertEqual(WatchPhoneTransfer.decision(forReply: row.reply), row.expected, row.name)
        }
    }

    /// What the Watch does when a request settles. "The file landed" means during this request, not
    /// "completed at some point this session": a queue download finished earlier, or a file the GC removed, must not
    /// stop the Watch waiting for, or downloading, the episode the listener just asked for. A "transferring" waits even
    /// when the iPhone reads out of reach: a lowered wrist reads that, so only the reachability check gives up.
    func test_settleAction_table() {
        typealias Action = WatchPhoneTransfer.SettleAction
        let rows: [(name: String, decision: WatchPhoneTransfer.ReplyDecision, fileLanded: Bool, expected: Action)] = [
            ("transferring: wait for the iPhone's file", .awaitPhone, false, .awaitPhone),
            ("anything else: download on the Watch", .downloadOnWatch, false, .downloadOnWatch),
            ("the file outran its own transferring: nothing to wait for", .awaitPhone, true, .alreadyHere),
            ("the file landed before a timeout settled the request: no second download", .downloadOnWatch, true,
             .alreadyHere),
        ]
        for row in rows {
            XCTAssertEqual(WatchPhoneTransfer.settleAction(decision: row.decision, fileLanded: row.fileLanded),
                           row.expected, row.name)
        }
    }

    /// watchOS reports the iPhone reachable only while the Watch app is in the foreground. A background launch or a
    /// lowered wrist reads unreachable with the iPhone right there, so only an active app gives up on the iPhone's file.
    func test_sweepsPendingTransfers_onlyWhileActive_table() {
        let rows: [(name: String, active: Bool, reachable: Bool, expected: Bool)] = [
            ("active, the iPhone out of reach", true, false, true),
            ("active, the iPhone in reach", true, true, false),
            ("a background launch or a lowered wrist reads unreachable", false, false, false),
            ("EDGE: in the background and reachable (a workout)", false, true, false),
        ]
        for row in rows {
            XCTAssertEqual(WatchPhoneTransfer.sweepsPendingTransfers(appActive: row.active, phoneReachable: row.reachable),
                           row.expected, row.name)
        }
    }

    /// A low battery never ends a wait the iPhone may still answer, and never sends the cancel. When the iPhone
    /// itself gave up there is nothing to wait for: the Watch download runs, and its battery skip is what the row shows.
    func test_fallbackAction_table() {
        let rows: [(name: String, stillSending: Bool, canDownload: Bool, expected: WatchPhoneTransfer.FallbackAction)] = [
            ("out of reach, battery fine: download here and stop the iPhone", true, true, .downloadOnWatch(sendCancel: true)),
            ("out of reach, battery too low: keep waiting for the iPhone", true, false, .keepWaiting),
            ("the iPhone gave up, battery fine: download here", false, true, .downloadOnWatch(sendCancel: false)),
            ("the iPhone gave up, battery too low: nothing to wait for; the download records the skip",
             false, false, .downloadOnWatch(sendCancel: false)),
        ]
        for row in rows {
            XCTAssertEqual(WatchPhoneTransfer.fallbackAction(phoneStillSending: row.stillSending,
                                                             canDownloadOnWatch: row.canDownload),
                           row.expected, row.name)
        }
    }

    /// A file from the iPhone is kept only while something on the Watch still wants the episode. A file already in
    /// WatchConnectivity's inbox must not bring back an episode the listener cancelled or deleted.
    func test_keepsArrivingFile_table() {
        let rows: [(name: String, pending: Bool, asking: Bool, downloading: Bool, queued: Bool, failed: Bool,
                    expected: Bool)] = [
            ("a pending transfer", true, false, false, false, false, true),
            ("the file outran its own transferring", false, true, false, false, false, true),
            ("a Watch download of it is running: the iPhone's copy came first", false, false, true, false, false, true),
            ("a Watch download of it waits its turn", false, false, false, true, false, true),
            ("the Watch's own attempt failed", false, false, false, false, true, true),
            ("nothing wants it: the listener cancelled or deleted it", false, false, false, false, false, false),
        ]
        for row in rows {
            XCTAssertEqual(WatchPhoneTransfer.keepsArrivingFile(pending: row.pending, asking: row.asking,
                                                                downloading: row.downloading, queued: row.queued,
                                                                failed: row.failed),
                           row.expected, row.name)
        }
    }

    /// An answer that comes after its request settled (a timeout, an error, a cancel, a queue change) is not acted on.
    /// A late "transferring" means the iPhone started a transfer nothing tracks, so the Watch tells it to stop.
    func test_lateAnswer_sendsCancelOnlyForTransferring_table() {
        let rows: [(name: String, reply: [String: Any]?, expected: Bool)] = [
            ("a late transferring started an untracked transfer", ["status": "transferring"], true),
            ("a late unavailable started nothing", ["status": "unavailable"], false),
            ("an old iPhone's ok started nothing", ["status": "ok"], false),
            ("a late error started nothing", nil, false),
        ]
        for row in rows {
            XCTAssertEqual(WatchPhoneTransfer.lateAnswerSendsCancel(WatchPhoneTransfer.decision(forReply: row.reply)),
                           row.expected, row.name)
        }
    }

    // MARK: - The iPhone answers

    func test_phoneReply_table() {
        let file = URL(fileURLWithPath: "/tmp/episode.mp3")
        let rows: [(name: String, syncEnabled: Bool, fileURL: URL?, expected: String)] = [
            ("Sync to Apple Watch off: never a file", false, file, "disabled"),
            ("EDGE: sync off and no file", false, nil, "disabled"),
            ("not downloaded on the iPhone", true, nil, "unavailable"),
            ("downloaded: the iPhone sends it", true, file, "transferring"),
        ]
        for row in rows {
            let reply = WatchPhoneTransfer.reply(syncEnabled: row.syncEnabled, fileURL: row.fileURL)
            XCTAssertEqual(reply["status"] as? String, row.expected, row.name)
            XCTAssertEqual(reply.count, 1, "\(row.name): the reply carries the status only, never the file's path")
        }
    }

    // MARK: - Pending transfers on the Watch

    func test_pending_roundTripsThroughDefaultsData() throws {
        let pending: [String: WatchPhoneTransfer.Pending] = [
            "ep-1": .init(url: "https://cdn.example/1.mp3", title: "One", origin: "user",
                          feedUrl: "https://example.com/feed"),
            "ep-2": .init(url: "https://cdn.example/2.mp3", title: "Two", origin: "queue", feedUrl: nil),
        ]
        let suite = "WatchPhoneTransferTests-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        defaults.set(WatchPhoneTransfer.pendingData(pending), forKey: WatchPhoneTransfer.pendingDefaultsKey)
        let read = WatchPhoneTransfer.pending(fromDefaultsData: defaults.data(forKey: WatchPhoneTransfer.pendingDefaultsKey))

        XCTAssertEqual(read, pending)
        XCTAssertNotNil(defaults.data(forKey: WatchPhoneTransfer.pendingDefaultsKey), "stored as Data")

        let unreadable: [(name: String, data: Data?)] = [
            ("nothing stored yet", nil),
            ("EDGE: a blob that isn't the map", Data("not json".utf8)),
        ]
        for row in unreadable {
            XCTAssertEqual(WatchPhoneTransfer.pending(fromDefaultsData: row.data), [:], row.name)
        }
    }

    /// A queue auto-download follows queue membership, so its pending transfer is abandoned when the episode leaves the
    /// queue. One the listener asked for stays.
    func test_transfersToAbandon_onlyQueueOriginLeftTheQueue() {
        func pending(_ origin: String) -> WatchPhoneTransfer.Pending {
            .init(url: "https://cdn.example/a.mp3", title: "A", origin: origin, feedUrl: nil)
        }
        let rows: [(name: String, pending: [String: WatchPhoneTransfer.Pending], queue: Set<String>, expected: [String])] = [
            ("queue-origin episodes that left the queue, sorted",
             ["d": pending("queue"), "a": pending("queue"), "b": pending("queue")], ["a"], ["b", "d"]),
            ("a listener's download stays when its episode isn't queued", ["c": pending("user")], [], []),
            ("still queued: kept", ["a": pending("queue")], ["a", "z"], []),
            ("EDGE: nothing pending", [:], ["a"], []),
        ]
        for row in rows {
            XCTAssertEqual(WatchPhoneTransfer.transfersToAbandon(pending: row.pending, queueIds: row.queue),
                           row.expected, row.name)
        }
    }
}
