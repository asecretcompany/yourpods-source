import XCTest
import os
@testable import YourPods

/// Two ways a download can end up storing something that is not the episode.
///
/// **1. The credential the caller could not supply.** `QueueItem.authHeaders` is
/// excluded from `CodingKeys` — credentials are never persisted next to the
/// queue — so every item that came back from `restoreQueue()` or a Pro
/// queue-sync rebuild carries `nil` headers even when its feed needs Basic auth.
/// Playback re-derives them (`AudioManager.playEpisode`) and
/// `resumePendingProtectedDownloads()` re-derives them, but
/// `QueueView.downloadAction` passes `item.authHeaders` straight into
/// `downloadEpisode`, which had no fallback of its own. Downloading a protected
/// episode from Up Next after a relaunch therefore went out unauthenticated.
///
/// **2. The 401 body.** `URLSession` reports "401 Unauthorized, here is the
/// body" as a *successful* transfer, and `handleDownloadCompleted` moved
/// whatever it was handed into `Downloads/` and wrote it to the manifest. After
/// that the episode reports `isDownloaded == true` and the local-first playback
/// branch prefers the garbage file over the streamable URL — permanently, since
/// nothing ever re-checks it.
///
/// These tests drive the real `downloadEpisode` entry point, with the network
/// call itself replaced through `protectedDownloader`, so the assertions are
/// about the request that actually goes out and the disk state that actually
/// results — not about a helper that the production path could stop calling.
@MainActor
final class DownloadIntegrityTests: XCTestCase {

    /// Every guid this class puts into the shared, real `Documents/Downloads`.
    /// See `DownloadsDirectoryTestSupport` for why cleanup is mandatory here.
    private var createdGuids: [String] = []

    private static let guidPrefix = "download-integrity-"

    override func setUp() async throws {
        try await super.setUp()
        DownloadsDirectoryTestSupport.purgeStaleArtifacts(withGuidPrefixes: [Self.guidPrefix])
    }

    override func tearDown() async throws {
        DownloadsDirectoryTestSupport.removeArtifacts(forGuids: createdGuids)
        createdGuids = []
        try await super.tearDown()
    }

    private func newGuid() -> String {
        let guid = "\(Self.guidPrefix)\(UUID().uuidString)"
        createdGuids.append(guid)
        return guid
    }

    private func newFeedUrl() -> String {
        "https://protected.example.com/feed-\(UUID().uuidString).xml"
    }

    /// Captures resolver calls without a mutable local in an `@escaping` closure.
    private final class FeedCapture {
        var feeds: [String] = []
        func record(_ feed: String) { feeds.append(feed) }
    }

    // MARK: - Prong 1: the header a queue item lost across a relaunch

    /// The Up Next path: `QueueView.downloadAction` hands `downloadEpisode` the
    /// `nil` that `QueueItem` was restored with. `downloadEpisode` must re-derive
    /// the header itself, the same way `AudioManager.playEpisode` does — and
    /// taking the protected branch is observable, because that branch is the one
    /// that records a resumable pending entry.
    func test_downloadEpisode_reDerivesTheAuthHeader_whenTheQueueItemLostItAcrossARelaunch() async throws {
        let guid = newGuid()
        let feed = newFeedUrl()

        let dm = DownloadManager()
        try await dm.waitUntilReady()
        let capture = FeedCapture()
        dm.authHeaderResolver = { url in
            capture.record(url)
            return url == feed ? "Basic cmVkZXJpdmVk" : nil
        }

        dm.downloadEpisode(
            guid: guid,
            audioUrl: "http://127.0.0.1:1/episode.mp3",
            authHeaders: nil,          // exactly what a restored QueueItem carries
            podcastUrl: feed
        )

        XCTAssertEqual(
            capture.feeds.filter { $0 == feed }.count, 1,
            "downloadEpisode must consult authHeaderResolver when the caller has no header to give it — otherwise a protected episode downloaded from Up Next goes out unauthenticated"
        )
        XCTAssertNotNil(
            DownloadsDirectoryTestSupport.pendingEntries()[guid],
            "a re-derived header must put the download on the protected (foreground + resumable) path; no pending entry means it went out on the public background session with no credential at all"
        )
    }

    /// The fallback must not fire when the caller already supplied a header —
    /// a redundant synchronous Keychain query on the main thread for every
    /// download is exactly what `AudioManager` takes care to avoid.
    func test_downloadEpisode_doesNotConsultTheResolver_whenTheCallerSuppliedAHeader() async throws {
        let guid = newGuid()
        let feed = newFeedUrl()

        let dm = DownloadManager()
        try await dm.waitUntilReady()
        let capture = FeedCapture()
        dm.authHeaderResolver = { url in
            capture.record(url)
            return "Basic c2hvdWxkbm90YmV1c2Vk"
        }

        dm.downloadEpisode(
            guid: guid,
            audioUrl: "http://127.0.0.1:1/episode.mp3",
            authHeaders: ["Authorization": "Basic ZnJvbXRoZWNhbGxlcg=="],
            podcastUrl: feed
        )

        XCTAssertTrue(capture.feeds.isEmpty,
                      "the enqueue-time snapshot stays the fast path — the resolver is a fallback, not a second lookup on every download")
    }

    /// EDGE: no stored credential. The fallback must leave the public-feed path
    /// alone rather than fabricate a protected download that can never
    /// authenticate — the background session is strictly better for public feeds
    /// (it survives termination).
    func test_downloadEpisode_staysOnThePublicPath_whenNoCredentialIsStored() async throws {
        let guid = newGuid()
        let feed = newFeedUrl()

        let dm = DownloadManager()
        try await dm.waitUntilReady()
        dm.authHeaderResolver = { _ in nil }

        dm.downloadEpisode(
            guid: guid,
            audioUrl: "http://127.0.0.1:1/episode.mp3",
            authHeaders: nil,
            podcastUrl: feed
        )

        XCTAssertNil(
            DownloadsDirectoryTestSupport.pendingEntries()[guid],
            "with no credential to attach there is nothing to resume — a pending entry here would be re-tried on every launch forever"
        )
    }

    /// The call-site pin for prong 1: the header must reach the *request*, not
    /// merely cause a different branch to be taken.
    func test_downloadEpisode_sendsTheReDerivedHeaderOnTheRequest() async throws {
        let guid = newGuid()
        let feed = newFeedUrl()
        let header = "Basic cmVkZXJpdmVkLW9uLXRoZS13aXJl"

        let dm = DownloadManager()
        try await dm.waitUntilReady()
        dm.authHeaderResolver = { $0 == feed ? header : nil }
        let stub = DownloadStub(statusCode: 200)
        dm.protectedDownloader = stub.perform

        dm.downloadEpisode(guid: guid, audioUrl: Self.audioUrl,
                           authHeaders: nil, podcastUrl: feed)

        let issued = await pollUntil { stub.request != nil }
        XCTAssertTrue(issued, "the download request was never issued")
        XCTAssertEqual(
            stub.request?.value(forHTTPHeaderField: "Authorization"), header,
            "the re-derived header must be attached to the request that goes out — resolving it and then not sending it is the same 401 by another route"
        )
    }

    // MARK: - Prong 2: a completed transfer is not necessarily an episode

    /// `URLSession` reports "401 Unauthorized, here is the body" as a successful
    /// transfer. Persisting that body makes `isDownloaded` true forever and the
    /// local-first playback branch prefers it over the streamable URL — so the
    /// episode is permanently unplayable, and nothing ever re-checks it.
    ///
    /// One row per failure class that a podcast host actually answers with:
    /// redirect-that-URLSession-surfaced, auth, forbidden, gone, server error.
    func test_downloadEpisode_rejectsNon2xx_leavingDiskManifestAndPendingClean() async throws {
        for status in [301, 400, 401, 403, 404, 410, 500, 503] {
            let guid = newGuid()
            let feed = newFeedUrl()

            let dm = DownloadManager()
        try await dm.waitUntilReady()
            let stub = DownloadStub(statusCode: status, body: Data("<html>401</html>".utf8))
            dm.protectedDownloader = stub.perform

            dm.downloadEpisode(guid: guid, audioUrl: Self.audioUrl,
                               authHeaders: ["Authorization": "Basic c3RhbGU="],
                               podcastUrl: feed)

            let settled = await pollUntil { dm.activeDownloads[guid]?.status == .failed }
            XCTAssertTrue(settled,
                          "HTTP \(status): the download must surface a failed state the UI can show, not silently succeed")

            XCTAssertFalse(dm.isDownloaded(guid),
                           "HTTP \(status): the response body was accepted as the episode")
            XCTAssertNil(DownloadsDirectoryTestSupport.manifestEntries()[guid],
                         "HTTP \(status): a rejected download must never reach the manifest — scanExistingDownloads() would resurrect it on every launch")
            XCTAssertFalse(
                FileManager.default.fileExists(
                    atPath: DownloadsDirectoryTestSupport.downloadedFileURL(for: guid).path),
                "HTTP \(status): a rejected download must not leave a file in Downloads/"
            )
            XCTAssertNil(DownloadsDirectoryTestSupport.pendingEntries()[guid],
                         "HTTP \(status): a definitively-refused download is resolved, not still pending")
            XCTAssertFalse(
                FileManager.default.fileExists(atPath: stub.deliveredLocation?.path ?? "/"),
                "HTTP \(status): the temporary body is ours to dispose of once we decline it — leaving it behind leaks tmp space on every retry"
            )
        }
    }

    /// Positive control: the rejection must be about the status code, not about
    /// the stubbed path — a guard that refuses everything is not a guard.
    func test_downloadEpisode_acceptsA2xxResponse_andRecordsTheDownload() async throws {
        for status in [200, 206, 299] {
            let guid = newGuid()
            let feed = newFeedUrl()

            let dm = DownloadManager()
        try await dm.waitUntilReady()
            let stub = DownloadStub(statusCode: status, body: Data("ID3 audio".utf8))
            dm.protectedDownloader = stub.perform

            dm.downloadEpisode(guid: guid, audioUrl: Self.audioUrl,
                               authHeaders: ["Authorization": "Basic Z29vZA=="],
                               podcastUrl: feed)

            let settled = await pollUntil { dm.isDownloaded(guid) }
            XCTAssertTrue(settled, "HTTP \(status): a successful download must be recorded")
            XCTAssertEqual(DownloadsDirectoryTestSupport.manifestEntries()[guid],
                           dm.localUrl(for: guid)?.lastPathComponent,
                           "HTTP \(status): the manifest must carry the stored filename")
            XCTAssertNil(dm.activeDownloads[guid],
                         "HTTP \(status): a completed download is no longer active")
            XCTAssertNil(DownloadsDirectoryTestSupport.pendingEntries()[guid],
                         "HTTP \(status): a completed protected download clears its pending entry")
        }
    }

    /// EDGE: a response with no status code at all (a non-HTTP `URLResponse`,
    /// which is what a `file://` transfer produces). There is nothing to reject
    /// on, so it must be accepted — treating "no status" as failure would break
    /// every non-HTTP transfer.
    func test_downloadEpisode_acceptsAResponseWithNoHTTPStatus() async throws {
        let guid = newGuid()
        let feed = newFeedUrl()

        let dm = DownloadManager()
        try await dm.waitUntilReady()
        let stub = DownloadStub(statusCode: nil, body: Data("ID3 audio".utf8))
        dm.protectedDownloader = stub.perform

        dm.downloadEpisode(guid: guid, audioUrl: Self.audioUrl,
                           authHeaders: ["Authorization": "Basic Z29vZA=="],
                           podcastUrl: feed)

        let recorded = await pollUntil { dm.isDownloaded(guid) }
        XCTAssertTrue(recorded,
                      "a transfer with no HTTP status carries no evidence of failure and must not be discarded")
    }

    // MARK: - Helpers

    /// Unreachable on purpose: nothing here is allowed to touch the network.
    private static let audioUrl = "http://127.0.0.1:1/episode.mp3"

    /// Stands in for `URLSession.shared.download(for:)`. Writes a real temp file
    /// (the production path is handed one it owns and must dispose of) and
    /// answers with whatever status the row under test needs.
    private final class DownloadStub: Sendable {
        let statusCode: Int?
        let body: Data

        /// Written by the download task, read by the test's poll loop: behind a lock.
        private struct Seen {
            var request: URLRequest?
            var deliveredLocation: URL?
        }
        private let seen = OSAllocatedUnfairLock(initialState: Seen())

        var request: URLRequest? { seen.withLock { $0.request } }
        var deliveredLocation: URL? { seen.withLock { $0.deliveredLocation } }

        init(statusCode: Int?, body: Data = Data("audio".utf8)) {
            self.statusCode = statusCode
            self.body = body
        }

        @Sendable func perform(_ request: URLRequest) async throws -> (URL, URLResponse) {
            seen.withLock { $0.request = request }
            let temp = FileManager.default.temporaryDirectory
                .appendingPathComponent("download-stub-\(UUID().uuidString)")
            try body.write(to: temp)
            seen.withLock { $0.deliveredLocation = temp }

            let url = request.url ?? URL(string: "https://example.com")!
            let response: URLResponse
            if let statusCode {
                response = HTTPURLResponse(url: url, statusCode: statusCode,
                                           httpVersion: "HTTP/1.1", headerFields: nil)!
            } else {
                response = URLResponse(url: url, mimeType: "audio/mpeg",
                                       expectedContentLength: body.count,
                                       textEncodingName: nil)
            }
            return (temp, response)
        }
    }

    /// Bounded cooperative wait — the download completes on an unstructured
    /// `Task` this test cannot await. No real-time sleep: yielding is what lets
    /// that main-actor task run.
    private func pollUntil(iterations: Int = 5_000, _ condition: () -> Bool) async -> Bool {
        for _ in 0..<iterations {
            if condition() { return true }
            await Task.yield()
        }
        return condition()
    }
}
