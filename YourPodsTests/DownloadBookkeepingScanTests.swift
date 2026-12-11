import XCTest
@testable import YourPods

/// `scanExistingDownloads()`'s pass 1 deletes any manifest-referenced file
/// below the 8 KB audio floor. That repair is right for a 401 body stored as an
/// episode — and catastrophic for the manager's own bookkeeping, which lives in
/// the same directory and is always far below the floor.
///
/// Every install that ran a build before this branch carries the state that
/// makes it fire. Pass 2 skipped only `_manifest.json`, so `_played_dates.json`
/// and `_pending.json` were adopted as downloads under the guids
/// `_played_dates` / `_pending`, and `saveManifest()` persisted those rows.
/// `init()` then runs `loadManifest()` → `scanExistingDownloads()` →
/// `loadPlayedDates()` → `loadPendingProtectedDownloads()`, in that order — so on
/// the first launch of a build carrying the repair, pass 1 deletes the user's
/// played-date history and the protected-download resume queue moments before
/// the two loaders go looking for them. A repair routine causing the worst data
/// loss in the file.
///
/// The rule under test is deliberately not a three-name list: everything the
/// manager writes for itself is a leading-underscore `.json` in `Downloads/`,
/// and no episode body ever is. A fourth bookkeeping file has to be safe the day
/// it is added, not the day someone remembers to update a list —
/// `test_scanExistingDownloads_protectsBookkeepingByRule_notByAThreeNameList`
/// is the one that fails if the fix is a list.
@MainActor
final class DownloadBookkeepingScanTests: XCTestCase {

    private static let guidPrefix = "bookkeeping-scan-"
    /// A guid that is legal in an RSS `<guid>` and starts with the character the
    /// bookkeeping rule keys on. Separate prefix so `purgeStaleArtifacts` can
    /// reach it — `_bookkeeping-scan-…` does not start with `bookkeeping-scan-`.
    private static let underscoreGuidPrefix = "_bookkeeping-scan-"
    private var createdGuids: [String] = []
    private var restores: [() -> Void] = []

    override func setUp() async throws {
        try await super.setUp()
        DownloadsDirectoryTestSupport.purgeStaleArtifacts(
            withGuidPrefixes: [Self.guidPrefix, Self.underscoreGuidPrefix])
    }

    override func tearDown() async throws {
        // Restore the shared files before dropping this test's own guids, so the
        // guid cleanup operates on the manifest the rest of the process expects.
        for restore in restores.reversed() { restore() }
        restores = []
        DownloadsDirectoryTestSupport.removeArtifacts(forGuids: createdGuids)
        createdGuids = []
        try await super.tearDown()
    }

    // MARK: - Shared-state helpers

    /// `Documents/Downloads` is the real, shared directory (see
    /// `DownloadsDirectoryTestSupport`), and these tests overwrite files the app
    /// itself owns. Snapshot before writing, put it back afterwards.
    private func takingOver(_ url: URL) {
        let backup = try? Data(contentsOf: url)
        restores.append {
            if let backup {
                try? backup.write(to: url, options: .atomic)
            } else {
                try? FileManager.default.removeItem(at: url)
            }
        }
    }

    private func newGuid() -> String {
        let guid = "\(Self.guidPrefix)\(UUID().uuidString)"
        createdGuids.append(guid)
        return guid
    }

    /// An episode guid that happens to begin with `_`. Nothing forbids it: RSS
    /// `<guid>` is an arbitrary string, and feeds in the wild use ids like
    /// `_ep0417`.
    private func newUnderscoreGuid() -> String {
        let guid = "\(Self.underscoreGuidPrefix)\(UUID().uuidString)"
        createdGuids.append(guid)
        return guid
    }

    private var downloadsDirectory: URL { DownloadsDirectoryTestSupport.downloadsDirectory }

    private func bookkeepingURL(_ filename: String) -> URL {
        downloadsDirectory.appendingPathComponent(filename)
    }

    /// Seed `_manifest.json` with `rows`, taking over the real file first.
    private func seedManifest(_ rows: [String: String]) throws {
        try FileManager.default.createDirectory(at: downloadsDirectory, withIntermediateDirectories: true)
        takingOver(DownloadsDirectoryTestSupport.manifestURL)
        var manifest = DownloadsDirectoryTestSupport.manifestEntries()
        for (guid, filename) in rows { manifest[guid] = filename }
        try JSONEncoder().encode(manifest)
            .write(to: DownloadsDirectoryTestSupport.manifestURL, options: .atomic)
    }

    /// A genuinely poisoned episode: a manifest row pointing at a few hundred
    /// bytes of refused-response body, exactly as the shipped build left it.
    @discardableResult
    private func plantPoisonedEpisode() throws -> (guid: String, url: URL) {
        let guid = newGuid()
        let url = DownloadsDirectoryTestSupport.downloadedFileURL(for: guid)
        try FileManager.default.createDirectory(at: downloadsDirectory, withIntermediateDirectories: true)
        try Data(repeating: 0x41, count: 412).write(to: url, options: .atomic)
        try seedManifest([guid: url.lastPathComponent])
        return (guid, url)
    }

    // MARK: - The user's played-date history

    /// The concrete first-launch failure the finding names.
    func test_scanExistingDownloads_keepsThePlayedDatesFile_whenAnOlderBuildAdoptedItAsADownload() async throws {
        let playedDatesURL = bookkeepingURL("_played_dates.json")
        takingOver(playedDatesURL)

        let episodeGuid = "played-history-\(UUID().uuidString)"
        let playedAt = Date(timeIntervalSince1970: 1_700_000_000)
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601   // exactly what savePlayedDates() writes
        let written = try encoder.encode([episodeGuid: playedAt])
        try written.write(to: playedDatesURL, options: .atomic)

        // The stale row every pre-branch install carries, plus a real poisoned
        // episode so this test also proves the repair is still armed.
        let poisoned = try plantPoisonedEpisode()
        try seedManifest(["_played_dates": "_played_dates.json"])

        let dm = DownloadManager()   // loadManifest → scanExistingDownloads → loadPlayedDates
        try await dm.waitUntilReady()

        XCTAssertTrue(
            FileManager.default.fileExists(atPath: playedDatesURL.path),
            "the scan must never delete _played_dates.json — it is the user's played-date history, " +
            "it is far below the 8 KB audio floor, and loadPlayedDates() runs immediately after the scan"
        )
        // Byte-identity is deliberately NOT asserted. It used to be, on the reasoning that
        // "a truncated or rewritten history is the same data loss with an extra step" — true
        // while nothing legitimately rewrote the file. The played-dates round-trip fix
        // introduced a one-shot v1 → v2 migration that rewrites it on the first launch that
        // can finally read it, so byte-identity now forbids a rewrite that is the point.
        // The claim this test actually makes is the surviving one: the scan does not destroy
        // the history. Assert that, not the bytes.
        XCTAssertNotNil(
            dm.playedDates[episodeGuid],
            "and the entry must still be there afterwards — the file surviving on disk is only " +
            "half the claim if what it holds did not survive with it"
        )
        XCTAssertNil(
            DownloadsDirectoryTestSupport.manifestEntries()["_played_dates"],
            "the bogus manifest row must still be purged — keeping the file is not a reason to keep " +
            "believing the bookkeeping is a download"
        )
        XCTAssertFalse(dm.isDownloaded("_played_dates"),
                       "the manager's own bookkeeping is not an episode")

        // Positive control: the self-heal is not disarmed by the fix.
        XCTAssertFalse(
            FileManager.default.fileExists(atPath: poisoned.url.path),
            "a genuinely poisoned episode body must still be deleted — a repair that stops repairing " +
            "is not a fix for a repair that deletes too much"
        )
        XCTAssertFalse(dm.isDownloaded(poisoned.guid),
                       "and its manifest row must still be dropped")
    }

    /// The other half of the finding's requirement: the history's *contents*
    /// must still reach `loadPlayedDates()`, which runs immediately after the
    /// scan.
    ///
    /// The reader defect this test was originally written around has since been fixed.
    ///
    /// It used to seed with `JSONEncoder`'s **default** date strategy rather than the
    /// `.iso8601` one `savePlayedDates()` writes, because `loadPlayedDates()` decoded with
    /// a stock `JSONDecoder` (`.deferredToDate`, i.e. a `Double`): an ISO date string threw,
    /// the `try?` discarded the whole file, and nothing this manager had ever written
    /// round-tripped. That was reported rather than fixed here, because repairing the reader
    /// is a *deletion*-causing change — the default policy is `.oncePlayed` and
    /// `cleanupExpiredDownloads` runs on every foreground, so the first launch that could
    /// finally read the history would expire everything in it.
    ///
    /// The played-dates round-trip fix landed that repair along with the answer to the
    /// deletion risk: a v1 file is grace-stamped to `now` and rewritten as v2, so the
    /// retention clock restarts instead of firing. The seed here is therefore the v2 shape
    /// the manager now actually writes, and the date is asserted exactly — a real
    /// round-trip, which is the stronger claim this test could not make before.
    /// (v1 grace-stamping has its own coverage in `PlayedDatesRoundTripTests`.)
    func test_scanExistingDownloads_leavesThePlayedDatesHistoryReadableByTheLoader() async throws {
        let playedDatesURL = bookkeepingURL("_played_dates.json")
        takingOver(playedDatesURL)

        let episodeGuid = "played-history-\(UUID().uuidString)"
        let playedAt = Date(timeIntervalSince1970: 1_700_000_000)
        let isoPlayedAt = ISO8601DateFormatter().string(from: playedAt)
        let v2 = #"{"version":2,"records":{"\#(episodeGuid)":{"date":"\#(isoPlayedAt)"}}}"#
        try Data(v2.utf8).write(to: playedDatesURL, options: .atomic)

        try seedManifest(["_played_dates": "_played_dates.json"])

        let dm = DownloadManager()
        try await dm.waitUntilReady()

        XCTAssertEqual(
            dm.playedDates[episodeGuid]?.timeIntervalSince1970,
            playedAt.timeIntervalSince1970,
            "loadPlayedDates() must still find the history after the scan — the scan running first " +
            "is exactly why deleting the file there destroys it"
        )
    }

    // MARK: - The protected-download resume queue

    func test_scanExistingDownloads_keepsThePendingFile_whenAnOlderBuildAdoptedItAsADownload() async throws {
        let pendingURL = DownloadsDirectoryTestSupport.pendingURL
        takingOver(pendingURL)

        let pendingGuid = newGuid()
        let entry = DownloadsDirectoryTestSupport.PendingEntry(
            audioUrl: "https://example.com/protected.mp3",
            podcastUrl: "https://example.com/feed.xml",
            privacyMode: false
        )
        try FileManager.default.createDirectory(at: downloadsDirectory, withIntermediateDirectories: true)
        try JSONEncoder().encode([pendingGuid: entry]).write(to: pendingURL, options: .atomic)

        try seedManifest(["_pending": "_pending.json"])

        let repairedManager = DownloadManager()
        try await repairedManager.waitUntilReady()
        try await repairedManager.waitUntilReady()

        XCTAssertTrue(
            FileManager.default.fileExists(atPath: pendingURL.path),
            "the scan must never delete _pending.json — it is the protected-download resume queue, " +
            "and deleting it strands every download that was in flight when the app was terminated"
        )
        XCTAssertEqual(
            DownloadsDirectoryTestSupport.pendingEntries()[pendingGuid], entry,
            "the resume queue's contents must survive the scan"
        )
        XCTAssertNil(
            DownloadsDirectoryTestSupport.manifestEntries()["_pending"],
            "the bogus manifest row must still be purged"
        )
    }

    // MARK: - A rule, not a list

    /// The three bookkeeping filenames that exist today are not the claim. The
    /// claim is that the manager never deletes its own `_*.json` in
    /// `Downloads/`, so the fourth one is safe on the day it is written.
    func test_scanExistingDownloads_protectsBookkeepingByRule_notByAThreeNameList() async throws {
        let futureURL = bookkeepingURL("_listening_stats.json")
        takingOver(futureURL)
        try FileManager.default.createDirectory(at: downloadsDirectory, withIntermediateDirectories: true)
        try Data("{\"minutes\":42}".utf8).write(to: futureURL, options: .atomic)

        try seedManifest(["_listening_stats": "_listening_stats.json"])

        let dm = DownloadManager()
        try await dm.waitUntilReady()

        XCTAssertTrue(
            FileManager.default.fileExists(atPath: futureURL.path),
            "a bookkeeping file this scan has never heard of must survive it — the protection has to " +
            "be the naming rule (leading underscore + .json, which no episode body ever has), not a " +
            "hardcoded list that is one commit behind whoever adds the next one"
        )
        XCTAssertNil(
            DownloadsDirectoryTestSupport.manifestEntries()["_listening_stats"],
            "and the bogus row must be purged by the same rule"
        )
        XCTAssertFalse(dm.isDownloaded("_listening_stats"),
                       "it is not an episode")
    }

    /// EDGE: the purge must be by the naming rule, not a side effect of the size
    /// floor. A `_played_dates.json` for a heavy library is comfortably over
    /// 8 KB, and the size branch never fires for it — so before this fix the row
    /// survived the scan and `isDownloaded("_played_dates")` stayed true, which
    /// is what put the bookkeeping into `DownloadsView` and made
    /// `deleteDownload("_played_dates")` a live way to erase it by hand.
    func test_scanExistingDownloads_purgesTheBookkeepingRow_evenWhenTheFileIsAboveTheSizeFloor() async throws {
        let playedDatesURL = bookkeepingURL("_played_dates.json")
        takingOver(playedDatesURL)
        try FileManager.default.createDirectory(at: downloadsDirectory, withIntermediateDirectories: true)

        // Valid JSON, and well over the 8 KB floor.
        let padded = Data(("{\"pad\":\"" + String(repeating: " ", count: 20_000) + "\"}").utf8)
        try padded.write(to: playedDatesURL, options: .atomic)

        try seedManifest(["_played_dates": "_played_dates.json"])

        let dm = DownloadManager()
        try await dm.waitUntilReady()

        XCTAssertTrue(FileManager.default.fileExists(atPath: playedDatesURL.path),
                      "still never deleted")
        XCTAssertNil(
            DownloadsDirectoryTestSupport.manifestEntries()["_played_dates"],
            "the row must be purged by the naming rule — the size floor cannot reach a large " +
            "bookkeeping file, so a size-only repair leaves the manager still calling it a download"
        )
        XCTAssertFalse(dm.isDownloaded("_played_dates"),
                       "and isDownloaded must be false, or it shows up in DownloadsView as an episode")
    }

    // MARK: - An episode guid is not bookkeeping, whatever it starts with

    /// The rule has to key on what the manager *wrote*, not on what the feed
    /// chose to call the episode.
    ///
    /// `<guid>` is an arbitrary string in RSS, and `_ep0417` is a legal one. The
    /// episode downloads normally and is stored as `<sha256-hex>.mp3` with the
    /// manifest row `_ep0417 → <hex>.mp3` — the filename carries no underscore
    /// at all. A rule that also asks "does the *guid* look like bookkeeping?"
    /// purges that row on every launch: `isDownloaded` goes false, the download
    /// vanishes from the UI, and pass 2 re-adopts the orphaned file under the
    /// hex as its guid — the user's download silently lost, the bytes silently
    /// kept forever.
    func test_scanExistingDownloads_keepsADownloadWhoseEpisodeGuidStartsWithAnUnderscore() async throws {
        let guid = newUnderscoreGuid()
        let url = DownloadsDirectoryTestSupport.downloadedFileURL(for: guid)
        try FileManager.default.createDirectory(at: downloadsDirectory, withIntermediateDirectories: true)
        // Comfortably over the 8 KB audio floor: nothing about this file is
        // implausible, so the only thing that can drop it is the guid.
        try Data(repeating: 0x49, count: 32 * 1024).write(to: url, options: .atomic)
        try seedManifest([guid: url.lastPathComponent])
        // Pass 2 re-adopts the orphaned file under `<hex>` when the bug fires —
        // register it so tearDown removes that row too.
        createdGuids.append(url.deletingPathExtension().lastPathComponent)

        let dm = DownloadManager()
        try await dm.waitUntilReady()

        XCTAssertTrue(
            dm.isDownloaded(guid),
            "an episode whose feed guid happens to start with '_' is still an episode — purging its " +
            "manifest row makes a real download disappear from the UI on every launch while the file " +
            "stays on disk forever"
        )
        XCTAssertEqual(
            DownloadsDirectoryTestSupport.manifestEntries()[guid], url.lastPathComponent,
            "and its manifest row must survive the scan"
        )
        XCTAssertTrue(
            FileManager.default.fileExists(atPath: url.path),
            "the audio file itself must be untouched"
        )
    }

    /// The other direction, so the fix above cannot be "stop purging anything":
    /// a row whose *filename* is bookkeeping is still purged even when its guid
    /// is an ordinary episode id.
    func test_scanExistingDownloads_stillPurgesABookkeepingFilename_underAnOrdinaryGuid() async throws {
        let statsURL = bookkeepingURL("_listening_stats.json")
        takingOver(statsURL)
        try FileManager.default.createDirectory(at: downloadsDirectory, withIntermediateDirectories: true)
        try Data("{\"minutes\":42}".utf8).write(to: statsURL, options: .atomic)

        let guid = newGuid()   // no underscore anywhere in the guid
        try seedManifest([guid: "_listening_stats.json"])

        let dm = DownloadManager()
        try await dm.waitUntilReady()

        XCTAssertNil(
            DownloadsDirectoryTestSupport.manifestEntries()[guid],
            "the filename is the discriminator: a row pointing at the manager's own bookkeeping must " +
            "be purged whatever the row is keyed under"
        )
        XCTAssertFalse(dm.isDownloaded(guid), "and it is not an episode")
        XCTAssertTrue(FileManager.default.fileExists(atPath: statsURL.path),
                      "while the file itself is still never deleted")
    }
}
