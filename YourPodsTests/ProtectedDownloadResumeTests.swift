import XCTest
@testable import YourPods

/// A protected-feed download uses a foreground `URLSession.shared`
/// session (background sessions strip the `Authorization` header), so unlike
/// public-feed downloads it does NOT survive app termination via the OS's own
/// background session. `DownloadManager` closes that gap by persisting a
/// pending-download record — episode guid + feed URL, never the credential —
/// before the network call starts, and re-triggering it from
/// `resumePendingProtectedDownloads()` at the next launch.
///
/// These tests construct a SECOND `DownloadManager` to stand in for "the next
/// launch": it shares no in-memory state with the first instance, only a real
/// temporary directory with the former process's foreground transfer parked, so anything
/// it acts on can only have come from what the first instance persisted to
/// disk. That is the actual claim being tested — not that the first
/// instance's `Task` happens to still be running.
@MainActor
final class ProtectedDownloadResumeTests: XCTestCase {

    /// Captures resolver calls without a mutable local in an `@escaping` closure.
    private final class FeedCapture {
        var feeds: [String] = []
        func record(_ feed: String) { feeds.append(feed) }
    }

    // MARK: - Shared-state hygiene

    /// The credential-only legacy fixture still uses the simulator's shared
    /// `Documents/Downloads`; cold-restart cases now use isolated directories and
    /// parked fake transfers. Originally three unresolved tests left three
    /// entries in `_pending.json` (measured: exactly 3), and
    /// `resumePendingProtectedDownloads()` walks *every* entry it finds, in
    /// every later test that constructs a manager. On a simulator whose data
    /// survives (a `-destination` device rather than an ephemeral parallel-test
    /// clone) that residue also accumulates across runs, which is why the
    /// class-level `setUp` sweeps by prefix as well.
    private var createdGuids: [String] = []
    private var isolatedDirectories: [URL] = []
    private var isolatedManagers: [DownloadManager] = []
    private var isolatedTransferGates: [DownloadTestGate] = []

    private func isolatedDirectory() throws -> URL {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("protected-resume-\(UUID())")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        isolatedDirectories.append(directory)
        return directory
    }

    /// A simulated former process cannot finish its live foreground request while the next manager
    /// decides recovery. Park the fake transfer; share only the explicit real temporary directory.
    private func makeIsolatedManager(in directory: URL) -> DownloadManager {
        let gate = DownloadTestGate()
        let manager = DownloadManager(downloadsDirectory: directory, transport: FakeDownloadTransport())
        manager.authHeaderResolver = { _ in nil }
        manager.protectedDownloader = { _ in
            await gate.wait()
            throw URLError(.cancelled)
        }
        isolatedTransferGates.append(gate)
        isolatedManagers.append(manager)
        return manager
    }

    /// Guid prefixes this class uses. Also the key to cleaning up residue from
    /// runs made *before* this tearDown existed: nothing alive today knows those
    /// entries' random suffixes, so prefix is the only handle on them.
    private static let guidPrefixes = [
        "resume-guid-", "resume-noheader-", "resume-stale-", "resume-nocred-"
    ]

    /// Once per class, never per test: the per-test hook is `tearDown`, and a
    /// per-test prefix purge would also erase the residue that
    /// `test_zzz_thisClassLeavesNoPendingResidue` exists to detect — a cleanup
    /// that hides the evidence its own guard depends on.
    override class func setUp() {
        super.setUp()
        DownloadsDirectoryTestSupport.purgeStaleArtifacts(withGuidPrefixes: guidPrefixes)
    }

    override func tearDown() async throws {
        for gate in isolatedTransferGates { await gate.open() }
        for manager in isolatedManagers {
            await manager.waitForSettledOperations()
            await manager.waitForRecordWrites()
        }
        isolatedManagers.removeAll()
        isolatedTransferGates.removeAll()
        for directory in isolatedDirectories { try? FileManager.default.removeItem(at: directory) }
        isolatedDirectories.removeAll()
        DownloadsDirectoryTestSupport.removeArtifacts(forGuids: createdGuids)
        createdGuids = []
        try await super.tearDown()
    }

    /// Mint a guid and register it for cleanup. Every guid this class hands to a
    /// `DownloadManager` must come from here.
    private func newGuid(_ kind: String) -> String {
        let guid = "resume-\(kind)-\(UUID().uuidString)"
        createdGuids.append(guid)
        return guid
    }

    // MARK: - Scenario: termination mid-download, then relaunch

    func test_resumePendingProtectedDownloads_reTriggersAfterSimulatedRelaunch() async throws {
        let directory = try isolatedDirectory()
        let guid = newGuid("guid")
        let podcastUrl = "https://protected.example.com/feed-\(UUID().uuidString).xml"

        // "Before termination": starting a protected download persists a
        // pending entry synchronously, before the network call ever runs.
        let dm1 = makeIsolatedManager(in: directory)
        dm1.downloadEpisode(
            guid: guid,
            audioUrl: "http://127.0.0.1:1/episode.mp3",
            authHeaders: ["Authorization": "Basic dGVzdDp0ZXN0"],
            podcastUrl: podcastUrl
        )
        XCTAssertEqual(dm1.activeDownloads[guid]?.status, .downloading,
                       "Precondition: the protected download must actually be in flight, or resuming it proves nothing")

        // "After relaunch": a brand-new manager sharing only the isolated on-disk state.
        let dm2 = makeIsolatedManager(in: directory)
        let capture = FeedCapture()
        dm2.authHeaderResolver = { feed in
            capture.record(feed)
            return feed == podcastUrl ? "Basic cmVzb2x2ZWQ=" : nil
        }

        await dm2.resumePendingProtectedDownloads()?.value

        // Preserve the exact per-feed assertion across the asynchronous decision boundary:
        // a resume that walks the same entry twice must still fail this test.
        XCTAssertEqual(capture.feeds.filter { $0 == podcastUrl }.count, 1,
                       "resume must look the header up again via the persisted feed URL, exactly once — it has no other way to authenticate the re-attempt")
        XCTAssertEqual(dm2.activeDownloads[guid]?.status, .downloading,
                       "A protected download interrupted by termination must be re-triggered on the next launch")
    }

    // MARK: - EDGE: credential not available yet at resume time

    func test_resumePendingProtectedDownloads_leavesEntryPending_whenHeaderNotYetAvailable() async throws {
        let directory = try isolatedDirectory()
        let guid = newGuid("noheader")
        let podcastUrl = "https://protected.example.com/feed-\(UUID().uuidString).xml"

        let dm1 = makeIsolatedManager(in: directory)
        dm1.downloadEpisode(
            guid: guid,
            audioUrl: "http://127.0.0.1:1/episode.mp3",
            authHeaders: ["Authorization": "Basic dGVzdDp0ZXN0"],
            podcastUrl: podcastUrl
        )

        // e.g. the Keychain item isn't reachable yet (device not unlocked
        // since reboot) — the resolver comes back empty.
        let dm2 = makeIsolatedManager(in: directory)
        dm2.authHeaderResolver = { _ in nil }
        await dm2.resumePendingProtectedDownloads()?.value

        XCTAssertNil(dm2.activeDownloads[guid],
                     "Without a header to attach, resume must not start an unauthenticated download")

        // A LATER launch, once the header becomes available again, must
        // still be able to recover it — proving this one left the entry
        // pending rather than dropping it as a failure.
        let dm3 = makeIsolatedManager(in: directory)
        dm3.authHeaderResolver = { feed in feed == podcastUrl ? "Basic cmVzb2x2ZWQ=" : nil }
        await dm3.resumePendingProtectedDownloads()?.value

        XCTAssertEqual(dm3.activeDownloads[guid]?.status, .downloading,
                       "A pending entry must survive an unsuccessful resume attempt so a later launch can still recover it")
    }

    // MARK: - EDGE: stale entry left behind by a completion/pending-clear race

    /// The real scenario this guards: `handleDownloadCompleted` moves the
    /// file, updates the manifest, and only THEN clears the pending entry
    /// (`DownloadManager.swift`) — so a crash landing between those two
    /// writes leaves a *fresh* relaunch with the completed download already
    /// visible (via the manifest, rebuilt by `scanExistingDownloads()` before
    /// this ever runs) but the stale pending entry still on disk, and
    /// critically, with NO `activeDownloads` entry at all — that dictionary
    /// is pure runtime state, never persisted, so a new process starts with
    /// it empty regardless of what the old process was doing when it died.
    ///
    /// This must run against a manager that never called `downloadEpisode`
    /// itself: reusing the instance that started the download would leave
    /// `activeDownloads[guid] != nil` satisfied on its own (synchronously, no
    /// `await` in between), which would let the guard's `isDownloaded(guid)`
    /// half rot away unnoticed — exactly what happened before this rewrite.
    func test_resumePendingProtectedDownloads_dropsStaleEntry_whenAlreadyDownloaded() async throws {
        let directory = try isolatedDirectory()
        let guid = newGuid("stale")
        let podcastUrl = "https://protected.example.com/feed-\(UUID().uuidString).xml"

        // "Before termination": start the protected download so a pending
        // entry is persisted to disk. This instance is discarded — the
        // crash-recovery path never reuses it.
        let dm1 = makeIsolatedManager(in: directory)
        dm1.downloadEpisode(
            guid: guid,
            audioUrl: "http://127.0.0.1:1/episode.mp3",
            authHeaders: ["Authorization": "Basic dGVzdDp0ZXN0"],
            podcastUrl: podcastUrl
        )

        // "After relaunch, and the download had actually finished": a FRESH
        // manager, so `activeDownloads[guid]` is nil for a reason that has
        // nothing to do with this test — it's simply empty runtime state on
        // a brand-new instance. `downloadedFiles` is set directly here to
        // stand in for what `scanExistingDownloads()` would have populated
        // from the manifest had the file genuinely been moved into place;
        // the crash this simulates is between the manifest save and the
        // pending-entry clear, so only the pending entry — never the
        // completed state — failed to reach disk.
        let dm2 = makeIsolatedManager(in: directory)
        XCTAssertNil(dm2.activeDownloads[guid],
                    "Precondition: a fresh instance must carry no activeDownloads entry for this guid — otherwise this test cannot isolate the isDownloaded(guid) branch of the guard from the activeDownloads[guid] != nil branch")
        dm2.downloadedFiles[guid] = URL(fileURLWithPath: "/tmp/\(guid).mp3")

        // Scope the resolver to the original feed. Clearing a completed entry must
        // not require credentials or start another transfer, even after async readiness.
        var resolvedOurFeed = false
        dm2.authHeaderResolver = { feed in
            if feed == podcastUrl { resolvedOurFeed = true }
            return feed == podcastUrl ? "Basic cmVzb2x2ZWQ=" : nil
        }
        await dm2.resumePendingProtectedDownloads()?.value

        XCTAssertFalse(resolvedOurFeed,
                       "An already-downloaded episode's stale pending entry must be dropped without a redundant re-download or a wasted Keychain lookup")
        XCTAssertNil(dm2.activeDownloads[guid],
                     "An already-downloaded episode must not be re-queued as a download in progress")

        // The entry must actually be cleared from the isolated shared disk file,
        // so another fresh manager cannot resurrect it.
        let pendingURL = directory.appendingPathComponent("_pending.json")
        let data = try Data(contentsOf: pendingURL)
        struct PersistedEntry: Decodable {
            let audioUrl: String
            let podcastUrl: String
            let privacyMode: Bool
        }
        let decoded = try JSONDecoder().decode([String: PersistedEntry].self, from: data)
        XCTAssertNil(decoded[guid],
                    "The stale entry must be cleared from _pending.json, not just skipped in memory for this one resume call")
    }

    // MARK: - Hard rule: the credential itself must never touch disk

    func test_pendingProtectedDownload_neverPersistsTheCredential() throws {
        let guid = newGuid("nocred")
        let podcastUrl = "https://protected.example.com/feed-\(UUID().uuidString).xml"
        let secretHeader = "Basic dGhpc2lzYXNlY3JldA=="

        let dm = DownloadManager()
        dm.downloadEpisode(
            guid: guid,
            audioUrl: "http://127.0.0.1:1/episode.mp3",
            authHeaders: ["Authorization": secretHeader],
            podcastUrl: podcastUrl
        )

        let pendingURL = FileManager.default
            .urls(for: .documentDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Downloads/_pending.json")
        let data = try Data(contentsOf: pendingURL)

        // Decode structurally rather than substring-matching the raw bytes:
        // JSONEncoder escapes "/" as "\/" in its default output, so a naive
        // `rawText.contains(podcastUrl)` check is unreliable for any URL.
        struct PersistedEntry: Decodable {
            let audioUrl: String
            let podcastUrl: String
            let privacyMode: Bool
        }
        let decoded = try JSONDecoder().decode([String: PersistedEntry].self, from: data)

        let entry = try XCTUnwrap(decoded[guid],
                                  "Precondition: the pending file must actually record this guid, or the negative assertion below is vacuous")
        XCTAssertEqual(entry.podcastUrl, podcastUrl,
                       "The feed URL must be persisted — it's what resumePendingProtectedDownloads uses to look the header up again")

        // Belt-and-braces: confirm the credential is absent from the raw
        // bytes too, not just missing from this struct's known fields.
        let raw = String(data: data, encoding: .utf8) ?? ""
        XCTAssertFalse(raw.contains(secretHeader),
                       "The Authorization header itself must NEVER be written to disk — only enough to re-derive it")
    }

    // MARK: - Guard: this class cleans up after itself

    /// Named to sort last: XCTest runs a class's methods in alphabetical order,
    /// so by the time this runs the three tests that deliberately leave a
    /// download unresolved have each had their `tearDown`. Before the tearDown
    /// existed this measured exactly 3 leftover entries per run; it must now
    /// measure 0.
    ///
    /// It cannot false-fail: if the ordering assumption is ever wrong this test
    /// simply runs before the residue exists and passes vacuously. That is the
    /// right trade — a shared-state guard that can only ever be *too quiet* is
    /// still worth more than the silent growth it replaced.
    func test_zzz_thisClassLeavesNoPendingResidue() {
        let residue = DownloadsDirectoryTestSupport.pendingEntries().keys
            .filter { guid in Self.guidPrefixes.contains { guid.hasPrefix($0) } }
            .sorted()
        XCTAssertEqual(
            residue, [],
            "this class left pending downloads in the simulator's shared Documents/Downloads — resumePendingProtectedDownloads() walks every entry it finds, so every later test in the process pays for them"
        )
    }
}
