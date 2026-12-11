import XCTest
import WatchConnectivity
@testable import YourPods

/// The iPhone half of "the iPhone's file first": answering `request_episode_file`, cancelling a
/// transfer the Watch no longer wants, and telling the Watch when a transfer fails.
///
/// `WatchService.shared` is the app's live service, so every seam it changes is restored in `tearDown`, and every test
/// uses episode ids of its own.
@MainActor
final class WatchEpisodeFileTests: XCTestCase {

    private var watchService: WatchService!
    private var mockSession: MockWatchSession!
    /// Held here because `WatchService.settingsManager` is weak.
    private var settings: SettingsManager?
    private var settingsSuite: String?
    /// The iPhone's downloads, by guid, as `episodeFileLookup` reads them.
    private var downloads: [String: URL] = [:]
    private var directory: URL!

    private var savedSession: WatchSessionProtocol?
    private var savedLookup: (@MainActor (String) -> URL?)?
    private weak var savedSettingsManager: SettingsManager?

    override func setUp() async throws {
        try await super.setUp()
        watchService = WatchService.shared
        savedSession = watchService.session
        savedLookup = watchService.episodeFileLookup
        savedSettingsManager = watchService.settingsManager

        mockSession = MockWatchSession()
        watchService.session = mockSession
        watchService.episodeFileLookup = { [weak self] in self?.downloads[$0] }
        let suite = "WatchEpisodeFile-\(UUID().uuidString)"
        settingsSuite = suite
        let settings = SettingsManager(defaults: try XCTUnwrap(UserDefaults(suiteName: suite)))
        self.settings = settings
        watchService.settingsManager = settings

        directory = FileManager.default.temporaryDirectory.appendingPathComponent("WatchEpisodeFileTests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    override func tearDown() async throws {
        if let savedSession { watchService.session = savedSession }
        if let savedLookup { watchService.episodeFileLookup = savedLookup }
        watchService.settingsManager = savedSettingsManager
        if let settingsSuite { UserDefaults().removePersistentDomain(forName: settingsSuite) }
        if let directory { try? FileManager.default.removeItem(at: directory) }
        settings = nil
        mockSession = nil
        downloads = [:]
        try await super.tearDown()
    }

    // MARK: - Helpers

    /// An episode id no other test uses.
    private func episode(_ name: String) -> String {
        "\(self.name.filter { $0.isLetter || $0.isNumber })-\(name)"
    }

    /// A completed iPhone download of `guid`: a real file, found through `episodeFileLookup`.
    @discardableResult
    private func downloaded(_ guid: String) throws -> URL {
        let file = directory.appendingPathComponent("\(UUID().uuidString).mp3")
        try Data("audio".utf8).write(to: file)
        downloads[guid] = file
        return file
    }

    /// Sends `message` as the Watch's `sendMessage` with a reply handler, and waits for the reply.
    private func ask(_ message: [String: Any]) async -> [String: Any]? {
        var reply: [String: Any]?
        let replied = expectation(description: "replied to \(message["command"] ?? "")")
        watchService.session(WCSession.default, didReceiveMessage: message) { response in
            reply = response
            replied.fulfill()
        }
        await fulfillment(of: [replied], timeout: 5)
        return reply
    }

    private func requestFile(_ guid: String, origin: String? = nil) async -> [String: Any]? {
        var message: [String: Any] = ["command": WatchPhoneTransfer.requestCommand, "episodeId": guid]
        message["origin"] = origin
        return await ask(message)
    }

    /// Lets every block already on the main queue run. A command reaches `handle(_:)`, which hops with
    /// `DispatchQueue.main.async`; the main queue runs blocks in order.
    private func drainMainQueue() async {
        let drained = expectation(description: "main queue drained")
        DispatchQueue.main.async { drained.fulfill() }
        await fulfillment(of: [drained], timeout: 5)
    }

    private var queuedFileIds: [String] {
        mockSession.queuedFiles.compactMap { $0.1["id"] as? String }
    }

    /// The `episode_file_failed` commands queued for the Watch, by episode id.
    private var failureNotices: [String] {
        mockSession.queuedUserInfos
            .filter { $0["command"] as? String == WatchPhoneTransfer.failedCommand }
            .compactMap { $0["episodeId"] as? String }
    }

    // MARK: - Answering request_episode_file

    func test_requestEpisodeFile_queuesTheFileWithIdAndOrigin_andRepliesTransferring() async throws {
        let rows: [(name: String, origin: String?, expectedOrigin: String)] = [
            ("a queue auto-download", "queue", "queue"),
            ("a listener's tap", "user", "user"),
            ("EDGE: no origin reads as the listener's", nil, "user"),
        ]
        for (index, row) in rows.enumerated() {
            let guid = episode("ep\(index)")
            let file = try downloaded(guid)

            let reply = await requestFile(guid, origin: row.origin)

            XCTAssertEqual(reply?["status"] as? String, "transferring", row.name)
            let queued = try XCTUnwrap(mockSession.queuedFiles.last, row.name)
            XCTAssertEqual(queued.0, file, row.name)
            XCTAssertEqual(queued.1 as? [String: String], ["id": guid, "origin": row.expectedOrigin],
                           "\(row.name): the metadata is the episode id and origin only")
        }
        XCTAssertEqual(mockSession.queuedFiles.count, rows.count, "one transfer per request")
    }

    func test_requestEpisodeFile_repliesUnavailable_whenNotDownloaded() async throws {
        let rows: [(name: String, message: [String: Any])] = [
            ("not downloaded on the iPhone",
             ["command": WatchPhoneTransfer.requestCommand, "episodeId": episode("missing")]),
            ("EDGE: no episode id", ["command": WatchPhoneTransfer.requestCommand]),
        ]
        for row in rows {
            let reply = await ask(row.message)
            XCTAssertEqual(reply?["status"] as? String, "unavailable", row.name)
        }
        XCTAssertTrue(mockSession.queuedFiles.isEmpty, "no file goes")
    }

    /// Sync to Apple Watch off (or not known yet) sends no file, even one the iPhone has: the Watch downloads it itself.
    func test_requestEpisodeFile_repliesDisabled_andSendsNoFile_whenSyncToWatchIsOffOrUnknown() async throws {
        let rows: [(name: String, configure: (WatchEpisodeFileTests) -> Void)] = [
            ("Sync to Apple Watch off", { $0.settings?.watchSyncEnabled = false }),
            ("no settings to read yet: not known to be on", { $0.watchService.settingsManager = nil }),
        ]
        for (index, row) in rows.enumerated() {
            let guid = episode("ep\(index)")
            try downloaded(guid)
            row.configure(self)

            let reply = await requestFile(guid, origin: "user")

            XCTAssertEqual(reply?["status"] as? String, "disabled", row.name)
        }
        XCTAssertTrue(mockSession.queuedFiles.isEmpty, "no file goes while sync is off or unknown")
    }

    // MARK: - Cancelling

    /// The Watch cancels over `sendMessage` when reachable and `transferUserInfo` when not (`sendActionDurably`).
    func test_cancelEpisodeFile_cancelsOnlyThatEpisodesTransfer() async throws {
        let service = watchService!
        let paths: [(name: String, deliver: ([String: Any]) -> Void)] = [
            ("a live message", { service.session(WCSession.default, didReceiveMessage: $0) }),
            ("a queued transfer", { service.session(WCSession.default, didReceiveUserInfo: $0) }),
        ]
        for path in paths {
            let cancelled = episode("\(path.name.filter(\.isLetter))Cancelled")
            let kept = episode("\(path.name.filter(\.isLetter))Kept")
            for guid in [cancelled, kept] {
                try downloaded(guid)
                _ = await requestFile(guid, origin: "queue")
            }

            path.deliver(["command": WatchPhoneTransfer.cancelCommand, "episodeId": cancelled])
            await drainMainQueue()

            XCTAssertEqual(mockSession.cancelledFileIds.last, cancelled, path.name)
            XCTAssertTrue(queuedFileIds.contains(kept), "\(path.name): another episode's transfer goes on")
            XCTAssertFalse(queuedFileIds.contains(cancelled), path.name)
        }
        XCTAssertEqual(mockSession.cancelledFileIds.count, paths.count, "each cancel touches one transfer")
    }

    // MARK: - A transfer that fails

    /// A failed transfer tells the Watch durably, so it downloads the episode itself. A transfer the Watch cancelled
    /// fails too, and must not: the Watch already chose. A later request for that episode is a new transfer.
    func test_fileTransferFinish_sendsEpisodeFileFailed_onlyForAnUncancelledFailure() async throws {
        let failed = episode("failed"), delivered = episode("delivered"), cancelled = episode("cancelled")
        for guid in [failed, delivered, cancelled] {
            try downloaded(guid)
            _ = await requestFile(guid, origin: "user")
        }
        watchService.session(WCSession.default,
                             didReceiveUserInfo: ["command": WatchPhoneTransfer.cancelCommand, "episodeId": cancelled])
        await drainMainQueue()

        watchService.episodeFileTransferDidFinish(episodeId: failed, failed: true)
        watchService.episodeFileTransferDidFinish(episodeId: delivered, failed: false)
        watchService.episodeFileTransferDidFinish(episodeId: cancelled, failed: true)
        watchService.episodeFileTransferDidFinish(episodeId: nil, failed: true)

        XCTAssertEqual(failureNotices, [failed], "only the uncancelled failure is reported")

        // The Watch asks again for the episode it cancelled; that transfer fails.
        _ = await requestFile(cancelled, origin: "user")
        watchService.episodeFileTransferDidFinish(episodeId: cancelled, failed: true)
        XCTAssertEqual(failureNotices, [failed, cancelled], "a new transfer's failure is reported again")

        // A cancel that found nothing outstanding must not hide the next request's failure.
        let stale = episode("staleCancel")
        watchService.session(WCSession.default,
                             didReceiveUserInfo: ["command": WatchPhoneTransfer.cancelCommand, "episodeId": stale])
        await drainMainQueue()
        try downloaded(stale)
        _ = await requestFile(stale, origin: "queue")
        watchService.episodeFileTransferDidFinish(episodeId: stale, failed: true)
        XCTAssertEqual(failureNotices, [failed, cancelled, stale])
    }
}
