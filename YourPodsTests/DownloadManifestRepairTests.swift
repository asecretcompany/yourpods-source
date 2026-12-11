import XCTest
@testable import YourPods

/// Two ways a `DownloadManager` can keep believing an episode is downloaded
/// when what is on disk is not an episode.
///
/// **1. Poisoned files already on disk.** The HTTP-status check added in this
/// branch stops *new* 401 bodies from being written to `Downloads/`, but it
/// does nothing for the ones the shipped build already wrote.
/// `scanExistingDownloads()` rebuilds `downloadedFiles` from the manifest on
/// the sole criterion `fileExists(atPath:)`, so a "download" that is four
/// hundred bytes of 401 HTML reports `isDownloaded == true` forever and the
/// local-first playback branch keeps preferring it. Nothing else in the app
/// ever re-checks a file already in the manifest, so without a repair pass an
/// existing user of a protected feed keeps a permanently unplayable episode.
///
/// **2. An empty feed URL reaching the Keychain.** `downloadEpisode`'s
/// credential fallback consults `authHeaderResolver` whenever the caller had no
/// header, guarded only on `podcastUrl != nil`. `""` is not a feed — it is a
/// synchronous main-thread Keychain query with nothing to look up.
@MainActor
final class DownloadManifestRepairTests: XCTestCase {

    private var createdGuids: [String] = []
    private static let guidPrefix = "manifest-repair-"

    override func setUp() {
        super.setUp()
        DownloadsDirectoryTestSupport.purgeStaleArtifacts(withGuidPrefixes: [Self.guidPrefix])
    }

    override func tearDown() {
        DownloadsDirectoryTestSupport.removeArtifacts(forGuids: createdGuids)
        createdGuids = []
        super.tearDown()
    }

    private func newGuid() -> String {
        let guid = "\(Self.guidPrefix)\(UUID().uuidString)"
        createdGuids.append(guid)
        return guid
    }

    /// Write a file of `byteCount` bytes at the location `DownloadManager`
    /// stores this guid's episode at, and record it in the on-disk manifest —
    /// i.e. exactly the state a shipped build left behind.
    private func plantDownload(guid: String, byteCount: Int) throws {
        let dir = DownloadsDirectoryTestSupport.downloadsDirectory
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)

        let url = DownloadsDirectoryTestSupport.downloadedFileURL(for: guid)
        try Data(repeating: 0x41, count: byteCount).write(to: url, options: .atomic)

        var manifest = DownloadsDirectoryTestSupport.manifestEntries()
        manifest[guid] = url.lastPathComponent
        let data = try JSONEncoder().encode(manifest)
        try data.write(to: DownloadsDirectoryTestSupport.manifestURL, options: .atomic)
    }

    // MARK: - Self-heal on scan

    /// A 401 body is a few hundred bytes; a podcast episode never is. The scan
    /// must drop the poisoned entry so the episode becomes streamable again,
    /// and must leave a plausible one strictly alone — a repair that drops
    /// everything is a downloads-wiping bug, not a repair.
    func test_scanExistingDownloads_dropsAnImplausiblySmallFile_andKeepsAPlausibleOne() async throws {
        let poisoned = newGuid()
        let real = newGuid()
        try plantDownload(guid: poisoned, byteCount: 412)      // a 401 HTML body
        try plantDownload(guid: real, byteCount: 9_000)        // > the 8 KB floor

        let dm = DownloadManager()   // scanExistingDownloads() runs in init()
        try await dm.waitUntilReady()

        XCTAssertFalse(
            dm.isDownloaded(poisoned),
            "a manifest entry whose file is far too small to be audio must not survive the scan — " +
            "isDownloaded == true here is what makes the episode permanently unplayable"
        )
        XCTAssertTrue(
            dm.isDownloaded(real),
            "a plausible episode file must be left alone — a repair that drops everything deletes the user's downloads"
        )
        XCTAssertNil(
            DownloadsDirectoryTestSupport.manifestEntries()[poisoned],
            "the drop must be persisted, or the next launch resurrects it"
        )
        XCTAssertEqual(
            DownloadsDirectoryTestSupport.manifestEntries()[real],
            DownloadsDirectoryTestSupport.downloadedFileURL(for: real).lastPathComponent,
            "the plausible entry must still be in the manifest afterwards"
        )
    }

    /// The dropped file has to go too. `scanExistingDownloads`'s second pass
    /// adopts any file in `Downloads/` that no manifest entry claims, using the
    /// filename as the guid — so a poisoned file left on disk is re-adopted
    /// under a junk guid on the very same pass that dropped it.
    func test_scanExistingDownloads_removesTheDroppedFile_soItCannotBeReAdoptedAsLegacy() async throws {
        let poisoned = newGuid()
        try plantDownload(guid: poisoned, byteCount: 412)
        let fileURL = DownloadsDirectoryTestSupport.downloadedFileURL(for: poisoned)

        let repairedManager = DownloadManager()
        try await repairedManager.waitUntilReady()
        try await repairedManager.waitUntilReady()

        XCTAssertFalse(
            FileManager.default.fileExists(atPath: fileURL.path),
            "the poisoned body must be deleted, not merely unlinked from the manifest"
        )
        XCTAssertNil(
            DownloadsDirectoryTestSupport.manifestEntries()[fileURL.deletingPathExtension().lastPathComponent],
            "the legacy-adoption pass must not re-claim the file the repair just dropped"
        )
    }

    /// EDGE: the boundary itself. 8 KB is under a second of audio at any
    /// bitrate this app streams, so the floor is exclusive — a file exactly at
    /// it is kept.
    func test_scanExistingDownloads_keepsAFileExactlyAtTheFloor() async throws {
        let atFloor = newGuid()
        try plantDownload(guid: atFloor, byteCount: 8 * 1024)

        let dm = DownloadManager()
        try await dm.waitUntilReady()

        XCTAssertTrue(dm.isDownloaded(atFloor),
                      "the floor is exclusive — only files strictly below it are implausible")
    }

    /// The manager's own bookkeeping files live in `Downloads/` alongside the
    /// episodes, and the legacy-adoption pass skipped only `_manifest.json` —
    /// so `_pending.json` and `_played_dates.json` were being adopted as
    /// downloads under the guids `_pending` and `_played_dates`.
    func test_scanExistingDownloads_neverAdoptsItsOwnBookkeepingFilesAsDownloads() async throws {
        let dir = DownloadsDirectoryTestSupport.downloadsDirectory
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let playedDates = dir.appendingPathComponent("_played_dates.json")

        // Restore whatever the app/other tests had there — this file is shared
        // state and this test deliberately overwrites it.
        let backup = try? Data(contentsOf: playedDates)
        addTeardownBlock {
            if let backup {
                try? backup.write(to: playedDates, options: .atomic)
            } else {
                try? FileManager.default.removeItem(at: playedDates)
            }
        }

        // Large enough that a size floor alone would not save us, and still
        // valid JSON so nothing else in init() has to cope with garbage.
        let padded = Data(("{\"pad\":\"" + String(repeating: " ", count: 20_000) + "\"}").utf8)
        try padded.write(to: playedDates, options: .atomic)

        let dm = DownloadManager()
        try await dm.waitUntilReady()

        XCTAssertFalse(dm.isDownloaded("_played_dates"),
                       "the manager's own bookkeeping file is not an episode")
        XCTAssertNil(DownloadsDirectoryTestSupport.manifestEntries()["_played_dates"],
                     "and it must not be written into the manifest as one")
    }

    // MARK: - The empty feed URL

    /// Captures resolver calls without a mutable local in an `@escaping` closure.
    private final class FeedCapture {
        var feeds: [String] = []
        func record(_ feed: String) { feeds.append(feed) }
    }

    func test_downloadEpisode_doesNotQueryTheKeychain_forAnEmptyPodcastUrl() async throws {
        let guid = newGuid()

        let dm = DownloadManager()
        try await dm.waitUntilReady()
        let capture = FeedCapture()
        dm.authHeaderResolver = { capture.record($0); return nil }

        dm.downloadEpisode(
            guid: guid,
            audioUrl: "http://127.0.0.1:1/episode.mp3",
            authHeaders: nil,
            podcastUrl: ""
        )

        XCTAssertTrue(
            capture.feeds.isEmpty,
            "an empty feed URL is not a Keychain key — querying it is a synchronous main-thread " +
            "lookup that can only ever miss, on every public-feed download that carries one"
        )
    }
}
