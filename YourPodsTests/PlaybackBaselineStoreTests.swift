/// Per-episode CAS baseline persistence — per the sync contract (iOS side).
///
/// The store answers one question: "what `version` did this device last *agree* with
/// the server on for this episode?" Everything about the CAS protocol hangs off that
/// answer being right, and every way of getting it wrong is silent:
///
/// - Advance on receipt of a conflict rather than on an ack and the client claims
///   agreement on a value the server does not hold; the next push matches, the write
///   lands, and "each device keeps its own value" becomes last-write-wins churn.
/// - Normalize the key and the ack maps to nothing; the row stays dirty forever and
///   re-conflicts every cycle.
/// - Share one file across profiles and a version from one account silently authorizes
///   a write in another.
///
/// None of those produce an error, a log line, or a failed request. They produce wrong
/// numbers on the user's screen weeks later, which is why this is tested at the level of
/// "what did you store" rather than "did the call succeed".
import XCTest
@testable import YourPods

@MainActor
final class PlaybackBaselineStoreTests: XCTestCase {

    private var tempDir: URL!
    private var fileURL: URL!

    override func setUp() async throws {
        try await super.setUp()
        tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("baseline-store-tests-\(UUID().uuidString)")
        try? FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        fileURL = tempDir.appendingPathComponent("playbackBaselines.json")
    }

    override func tearDown() async throws {
        try? FileManager.default.removeItem(at: tempDir)
        tempDir = nil
        fileURL = nil
        try await super.tearDown()
    }

    private func makeStore() -> PlaybackBaselineStore {
        PlaybackBaselineStore(fileURL: fileURL)
    }

    // MARK: - Reading

    func test_baseline_isNil_forEpisodeNeverSynced() {
        let store = makeStore()
        XCTAssertNil(store.baseline(for: "https://cdn.example.com/ep1.mp3"))
    }

    func test_recordAgreement_storesVersionAndCompleted() {
        let store = makeStore()
        store.recordAgreement(episodeUrl: "https://cdn.example.com/ep1.mp3", version: 42, completed: false)

        let baseline = store.baseline(for: "https://cdn.example.com/ep1.mp3")
        XCTAssertEqual(baseline?.syncedVersion, 42)
        XCTAssertEqual(baseline?.syncedCompleted, false)
    }

    func test_recordAgreement_overwritesEarlierAgreementForSameEpisode() {
        let store = makeStore()
        store.recordAgreement(episodeUrl: "https://cdn.example.com/ep1.mp3", version: 42, completed: false)
        store.recordAgreement(episodeUrl: "https://cdn.example.com/ep1.mp3", version: 43, completed: true)

        XCTAssertEqual(store.baseline(for: "https://cdn.example.com/ep1.mp3")?.syncedVersion, 43)
        XCTAssertEqual(store.baseline(for: "https://cdn.example.com/ep1.mp3")?.syncedCompleted, true)
    }

    // MARK: - Key identity (the server's echo rule)

    /// The server echoes `episodeUrl` back byte-for-byte and the client has no other key
    /// to map an ack by. Any normalization here — percent decoding, host case folding, a
    /// dropped query — means the ack lands on a key nothing pushed, the real row keeps its
    /// stale baseline, and it re-conflicts on every subsequent cycle with no error anywhere.
    func test_EDGE_baselineKeys_areVerbatim_notNormalized() {
        let store = makeStore()
        let encoded = "https://cdn.example.com/ep%20one.mp3"
        let decoded = "https://cdn.example.com/ep one.mp3"
        let upperHost = "https://CDN.example.com/ep1.mp3"
        let lowerHost = "https://cdn.example.com/ep1.mp3"

        store.recordAgreement(episodeUrl: encoded, version: 1, completed: false)
        store.recordAgreement(episodeUrl: upperHost, version: 2, completed: false)

        XCTAssertEqual(store.baseline(for: encoded)?.syncedVersion, 1)
        XCTAssertNil(store.baseline(for: decoded), "percent-encoding must not be folded")
        XCTAssertEqual(store.baseline(for: upperHost)?.syncedVersion, 2)
        XCTAssertNil(store.baseline(for: lowerHost), "host case must not be folded")
    }

    func test_EDGE_emptyEpisodeUrl_isNotStored() {
        let store = makeStore()
        store.recordAgreement(episodeUrl: "", version: 7, completed: false)
        XCTAssertNil(store.baseline(for: ""), "an empty key would collide across every episode missing a URL")
    }

    // MARK: - Persistence

    func test_baselines_surviveAcrossStoreInstances() {
        let store = makeStore()
        store.recordAgreement(episodeUrl: "https://cdn.example.com/ep1.mp3", version: 42, completed: true)
        store.persist()

        let reloaded = makeStore()
        XCTAssertEqual(reloaded.baseline(for: "https://cdn.example.com/ep1.mp3")?.syncedVersion, 42)
        XCTAssertEqual(reloaded.baseline(for: "https://cdn.example.com/ep1.mp3")?.syncedCompleted, true)
    }

    /// A baseline that only exists in memory is worse than no baseline: the next launch
    /// pushes `0` ("I believe no row exists"), the server conflicts, and step (0) resolves
    /// it by legacy semantics — so an un-persisted store degrades the CAS path back to
    /// legacy last-write-wins on every cold start while looking like it works in a
    /// single session.
    func test_persistedFile_isReadableAsJSON() throws {
        let store = makeStore()
        store.recordAgreement(episodeUrl: "https://cdn.example.com/ep1.mp3", version: 9, completed: false)
        store.persist()

        let data = try Data(contentsOf: fileURL)
        let json = try JSONSerialization.jsonObject(with: data) as? [String: Any]
        XCTAssertNotNil(json?["https://cdn.example.com/ep1.mp3"])
    }

    /// The profile-scoped default path lives in Application Support, which a fresh install or a fresh
    /// simulator may not have created yet. `data.write(to:options: .atomic)` does not create a parent
    /// directory, so without this the write failed with a logged error and the baseline lived in memory
    /// only (the cold-start degradation above). `persistCompletionOutbox` creates its directory first.
    func test_persist_createsParentDirectory_whenMissing() {
        let nested = tempDir
            .appendingPathComponent("not-created-yet-\(UUID().uuidString)", isDirectory: true)
            .appendingPathComponent("playbackBaselines.json")
        XCTAssertFalse(FileManager.default.fileExists(atPath: nested.deletingLastPathComponent().path),
                       "precondition: the parent directory must not exist")

        let store = PlaybackBaselineStore(fileURL: nested)
        store.recordAgreement(episodeUrl: "https://cdn.example.com/ep1.mp3", version: 42, completed: true)
        store.persist()

        XCTAssertTrue(FileManager.default.fileExists(atPath: nested.path),
                      "persist() must create the missing parent directory, not fail the write")
        let reloaded = PlaybackBaselineStore(fileURL: nested)
        XCTAssertEqual(reloaded.baseline(for: "https://cdn.example.com/ep1.mp3")?.syncedVersion, 42)
        XCTAssertEqual(reloaded.baseline(for: "https://cdn.example.com/ep1.mp3")?.syncedCompleted, true)
    }

    func test_missingFile_loadsEmpty_withoutThrowing() {
        let store = makeStore()
        XCTAssertEqual(store.count, 0)
    }

    func test_corruptFile_loadsEmpty_ratherThanCrashing() throws {
        try Data("{not json".utf8).write(to: fileURL)
        let store = makeStore()
        XCTAssertEqual(store.count, 0, "a corrupt baseline file must degrade to legacy LWW, never crash the sync")
    }

    // MARK: - Profile isolation

    /// Versions are per-account row counters. A version learned under one profile is a
    /// meaningless integer under another, and if it happens to match it authorizes a write
    /// the client never agreed to. `actionMap` is profile-scoped for the same reason.
    func test_fileURL_isProfileScoped() {
        let global = PlaybackBaselineStore.fileURL(forProfile: nil)
        let alsoGlobal = PlaybackBaselineStore.fileURL(forProfile: "global")
        let named = PlaybackBaselineStore.fileURL(forProfile: "work")

        XCTAssertEqual(global, alsoGlobal)
        XCTAssertNotEqual(global, named)
        XCTAssertTrue(named.lastPathComponent.contains("work"))
    }

    // MARK: - Seeding `syncedCompleted` at the moment of a local completed-transition tap

    /// No baseline existed yet (fresh install, or an episode never previously synced). The
    /// seed creates one at the `0` sentinel version — the same value `baseVersionForPush`
    /// already sends for "never agreed" — so the wire behaviour of the next push is
    /// unchanged, but `PlaybackReconciler.resolve` no longer takes its no-baseline step (0)
    /// branch: a baseline now exists, so a later conflict runs through the real
    /// `resolveCompleted` ladder instead of unconditionally OR-ing `completed`.
    func test_seedCompleted_createsPlaceholderBaseline_whenNoneExists() {
        let store = makeStore()
        store.seedCompleted(episodeUrl: "https://cdn.example.com/ep1.mp3", preActionValue: true)

        let baseline = store.baseline(for: "https://cdn.example.com/ep1.mp3")
        XCTAssertEqual(baseline?.syncedVersion, 0, "the sentinel — matches what baseVersionForPush already sends for no agreement")
        XCTAssertEqual(baseline?.syncedCompleted, true, "seeded with the value observed BEFORE this action, not after")
    }

    /// A baseline already existed (the pull path always produces one with a stale
    /// `syncedCompleted: false`). The seed must overwrite ONLY `syncedCompleted` — the
    /// existing `syncedVersion` must survive untouched, or the next ordinary push would
    /// carry a stale version and get refused for a reason that has nothing to do with this
    /// seed.
    func test_seedCompleted_onExistingBaseline_overwritesOnlyCompleted_preservesVersion() {
        let store = makeStore()
        store.recordAgreement(episodeUrl: "https://cdn.example.com/ep1.mp3", version: 42, completed: false)

        store.seedCompleted(episodeUrl: "https://cdn.example.com/ep1.mp3", preActionValue: true)

        let baseline = store.baseline(for: "https://cdn.example.com/ep1.mp3")
        XCTAssertEqual(baseline?.syncedVersion, 42, "seeding must not touch the version — only completed is being corrected")
        XCTAssertEqual(baseline?.syncedCompleted, true)
    }

    /// A baseline that only lives in memory is worse than none (same rationale as
    /// `recordAgreement`/`persist()` throughout this store) — a crash or suspension right
    /// after the tap must not silently revert to the old unseeded behaviour.
    func test_seedCompleted_persists_survivesAcrossStoreInstances() {
        let store = makeStore()
        store.seedCompleted(episodeUrl: "https://cdn.example.com/ep1.mp3", preActionValue: false)

        let reloaded = makeStore()
        XCTAssertEqual(reloaded.baseline(for: "https://cdn.example.com/ep1.mp3")?.syncedCompleted, false)
    }

    func test_seedCompleted_emptyEpisodeUrl_isNotStored() {
        let store = makeStore()
        store.seedCompleted(episodeUrl: "", preActionValue: true)
        XCTAssertNil(store.baseline(for: ""), "an empty key would collide across every episode missing a URL")
    }

    // MARK: - Clearing

    func test_clear_removesEveryBaseline_andPersists() {
        let store = makeStore()
        store.recordAgreement(episodeUrl: "https://cdn.example.com/ep1.mp3", version: 42, completed: false)
        store.persist()

        store.clear()
        XCTAssertEqual(store.count, 0)

        let reloaded = makeStore()
        XCTAssertEqual(reloaded.count, 0, "sign-out must not leave versions that outlive the account")
    }

    // MARK: - Stops owed to the server

    /// A stop that could not be sent outlives the process that made it, and replays with the very stamp it was made with: the
    /// server compares stamps at microsecond precision, so a copy rounded on its way through the file would miss. Stops are kept
    /// per profile, and the answer to an older stop of the same episode never retires a newer one. They live beside the
    /// baselines, never in their file.
    func test_recordedStops_surviveAReload_bitExact_perOwner_andRetireOnlyTheSentStamp() {
        let url = "https://cdn.example.com/stopped.mp3"
        let first = PlaybackStopEntry.fixture(owner: "p1", url: url, at: Date(timeIntervalSince1970: 1_700_000_000.123456789))
        makeStore().recordStop(first)

        let reloaded = makeStore()
        let pending = reloaded.pendingStops(owner: "p1")
        XCTAssertEqual(pending, [first], "a recorded stop survives a relaunch")
        XCTAssertEqual(pending.first?.eventTime.timeIntervalSinceReferenceDate.bitPattern,
                       first.eventTime.timeIntervalSinceReferenceDate.bitPattern, "with its stamp bit for bit")
        XCTAssertEqual(reloaded.pendingStops(owner: "p2"), [], "another profile's stop is not this profile's to send")
        XCTAssertFalse(FileManager.default.fileExists(atPath: fileURL.path), "a stop is not written into the baselines file")

        let newer = PlaybackStopEntry.fixture(owner: "p1", url: url, at: first.eventTime.addingTimeInterval(60))
        reloaded.recordStop(newer)
        XCTAssertFalse(reloaded.retireStop(episodeUrl: url, owner: "p1", stampedAt: first.eventTime),
                       "the answer to the older stop does not retire the newer one")
        XCTAssertEqual(makeStore().pendingStops(owner: "p1"), [newer], "a newer stop of the same episode replaces the older")
        XCTAssertTrue(reloaded.retireStop(episodeUrl: url, owner: "p1", stampedAt: newer.eventTime))
        XCTAssertEqual(makeStore().pendingStops(owner: "p1"), [], "a retired stop stays retired across a relaunch")
    }

    /// A claim this device landed for the episode after its stop makes the stop obsolete. A claim stamped before the stop does
    /// not, and nor does one stamped at the same instant: equal stamps land in arrival order, so the stop can be the later act.
    func test_supersedeStop_dropsOnlyAStopOlderThanTheClaim_andPendingStopsAreOldestFirst() {
        let store = makeStore()
        let start = Date(timeIntervalSince1970: 1_700_000_000)
        let rows: [(name: String, claimAfterStop: TimeInterval, survives: Bool)] = [
            ("a claim after the stop", 1, false),
            ("a claim at the same instant", 0, true),
            ("a claim before the stop", -1, true),
        ]
        for (index, row) in rows.enumerated() {
            let url = "https://cdn.example.com/stopped-\(index).mp3"
            let stamp = start.addingTimeInterval(TimeInterval(index))
            store.recordStop(.fixture(owner: "p1", url: url, at: stamp))
            store.supersedeStop(episodeUrl: url, owner: "p2", byClaimAt: stamp.addingTimeInterval(1))
            XCTAssertNotNil(store.pendingStop(for: url, owner: "p1"), "\(row.name): another profile's claim supersedes nothing")
            store.supersedeStop(episodeUrl: url, owner: "p1", byClaimAt: stamp.addingTimeInterval(row.claimAfterStop))
            XCTAssertEqual(store.pendingStop(for: url, owner: "p1") != nil, row.survives, row.name)
        }
        XCTAssertEqual(store.pendingStops(owner: "p1").map(\.eventTime), [start.addingTimeInterval(1), start.addingTimeInterval(2)],
                       "oldest first")
    }

    // MARK: - One stops file for every profile

    /// `PlayerManager.playbackBaselines` is built once, for the profile active at its first access, and a profile change inside
    /// the launch does not swap it. A stop owned by P2, recorded in the store built for P1, must still be owed after a relaunch
    /// with P2 active, or it is never replayed and Case 0 adopts the stopped episode back. Reachable from a
    /// Vault user's first sign-in: `recordStop` reads `lastLandedWrite` before its owner check, which builds the store under the
    /// Vault id. So every profile's stops live in one file beside the baselines, while the baselines stay per profile. Built
    /// with `init(profileId:)`, the path `PlayerManager` takes.
    func test_aStopOwnedByAnotherProfile_isStillOwedAfterARelaunchWithThatProfileActive() {
        let p1 = "stops-relaunch-p1-\(UUID().uuidString)"
        let p2 = "stops-relaunch-p2-\(UUID().uuidString)"
        let builtForP1 = PlaybackBaselineStore(profileId: p1)
        defer { builtForP1.removeStops(owner: p2) }
        let stop = PlaybackStopEntry.fixture(owner: p2, url: "https://cdn.example.com/p2-stop.mp3",
                                             at: Date(timeIntervalSince1970: 1_700_000_000.25))
        builtForP1.recordStop(stop)

        let relaunchedForP2 = PlaybackBaselineStore(profileId: p2)

        XCTAssertEqual(relaunchedForP2.pendingStops(owner: p2), [stop], "the stop P2 owes is still owed after the relaunch")
        XCTAssertEqual(relaunchedForP2.stopsFileURL.path, builtForP1.stopsFileURL.path, "one stops file for every profile")
        XCTAssertNotEqual(PlaybackBaselineStore.fileURL(forProfile: p1), PlaybackBaselineStore.fileURL(forProfile: p2),
                          "control: the baselines stay per profile")
    }

    /// EDGE: only the production stores share the stops file. A store built from its own baselines file (`init(fileURL:)`, the
    /// tests' seam) keeps its stops beside that file, so two tests whose UUID-named files sit in the same temporary folder cannot
    /// see each other's stops, or a previous run's.
    func test_EDGE_storesBuiltFromTwoBaselinesFilesInOneFolder_keepSeparateStops() {
        let a = PlaybackBaselineStore(fileURL: tempDir.appendingPathComponent("a-\(UUID().uuidString).json"))
        a.recordStop(.fixture(owner: "p", url: "https://cdn.example.com/a-stop.mp3", at: Date(timeIntervalSince1970: 1_700_000_000)))
        let b = PlaybackBaselineStore(fileURL: tempDir.appendingPathComponent("b-\(UUID().uuidString).json"))

        XCTAssertEqual(b.pendingStops(owner: "p"), [], "a stop recorded beside another baselines file is not this store's")
        XCTAssertNotEqual(a.stopsFileURL.path, b.stopsFileURL.path)
        XCTAssertEqual(PlaybackBaselineStore(profileId: "stops-hermetic-\(UUID().uuidString)").stopsFileURL.path,
                       PlaybackBaselineStore.sharedStopsFileURL.path, "control: a production store uses the shared file")
    }

    // MARK: - Stops leave with their profile

    /// Removing a profile drops what it still owed its server and nothing of another profile's, on disk as well as in memory. The
    /// last stop out takes the stops file with it: nothing is left to replay, and an empty file is just litter.
    func test_removeStops_dropsOnlyThatOwnersStops_andPersists() {
        let stale = Date(timeIntervalSince1970: 1_700_000_000)
        let store = makeStore()
        store.recordStop(.fixture(owner: "p", url: "https://cdn.example.com/p-1.mp3", at: stale))
        store.recordStop(.fixture(owner: "p", url: "https://cdn.example.com/p-2.mp3", at: stale.addingTimeInterval(1)))
        let kept = PlaybackStopEntry.fixture(owner: "q", url: "https://cdn.example.com/q-1.mp3", at: stale.addingTimeInterval(2))
        store.recordStop(kept)
        let stopsFile = store.stopsFileURL

        store.removeStops(owner: "p")

        XCTAssertEqual(store.pendingStops(owner: "p"), [], "every stop of the removed profile is gone")
        XCTAssertEqual(store.pendingStops(owner: "q"), [kept], "another profile's stop is not the removed profile's to drop")
        let reloaded = makeStore()
        XCTAssertEqual(reloaded.pendingStops(owner: "p"), [], "and stays gone across a relaunch")
        XCTAssertEqual(reloaded.pendingStops(owner: "q"), [kept], "while the other profile's stop is still owed after one")

        store.removeStops(owner: "p")
        XCTAssertTrue(FileManager.default.fileExists(atPath: stopsFile.path), "EDGE: dropping nothing loses none of the stops that remain")

        store.removeStops(owner: "q")
        XCTAssertEqual(makeStore().pendingStops(owner: "q"), [], "the last stop out leaves nothing to reload")
        XCTAssertFalse(FileManager.default.fileExists(atPath: stopsFile.path), "and no empty stops file behind")
    }

    /// `clear()` forgets the versions of every account, and the stops are of the same standing: kept past it they would be
    /// replayed under an account whose baselines it just dropped.
    func test_clear_dropsStopsToo() {
        let stale = Date(timeIntervalSince1970: 1_700_000_000)
        let store = makeStore()
        store.recordAgreement(episodeUrl: "https://cdn.example.com/ep1.mp3", version: 42, completed: false)
        store.recordStop(.fixture(owner: "p", url: "https://cdn.example.com/p-1.mp3", at: stale))
        store.recordStop(.fixture(owner: "q", url: "https://cdn.example.com/q-1.mp3", at: stale))

        store.clear()

        XCTAssertEqual(store.pendingStops(owner: "p"), [])
        XCTAssertEqual(store.pendingStops(owner: "q"), [], "every owner's stops, not one profile's")
        let reloaded = makeStore()
        XCTAssertEqual(reloaded.pendingStops(owner: "p"), [], "gone across a relaunch")
        XCTAssertEqual(reloaded.pendingStops(owner: "q"), [])
        XCTAssertEqual(reloaded.count, 0, "positive control: the baselines went with them")
    }

    // MARK: - Adopts the listener dismissed

    /// A row as `GET /playback/current` serves it, for the rows a dismissal is matched against.
    private func serverRow(url: String, version: Int64?, clientUpdatedAt: String? = "2026-10-30T10:00:00.000Z") -> ProPlaybackState {
        ProPlaybackState(podcastUrl: "https://example.com/feed.xml", episodeUrl: url, episodeGuid: "guid", positionSec: 0,
                         durationSec: nil, title: nil, podcastTitle: nil, artUrl: nil, updatedAt: nil, nowPlaying: true,
                         completed: false, hidden: nil, clientUpdatedAt: clientUpdatedAt, version: version)
    }

    /// A dismissal names the owner, the episode and the exact row: its `version` when it carries one, its stamp when the row has
    /// none. Another profile's read, another episode and a row that has changed are not the row the listener declined. It is
    /// on disk, and only the owner's release ends it.
    func test_aDismissedAdopt_matchesOnlyItsOwnerEpisodeAndRow_survivesARelaunch_andIsClearedByItsOwner() {
        let url = "https://cdn.example.com/declined.mp3"
        let versioned = serverRow(url: url, version: 7)
        let bareUrl = "https://cdn.example.com/declined-bare.mp3"
        let bare = serverRow(url: bareUrl, version: nil)
        let store = makeStore()
        store.recordDismissedAdopt(DismissedAdopt(owner: "p", row: versioned, dismissedAt: Date()))
        store.recordDismissedAdopt(DismissedAdopt(owner: "p", row: bare, dismissedAt: Date()))

        let rows: [(name: String, row: ProPlaybackState, owner: String, dismissed: Bool)] = [
            ("the row declined", versioned, "p", true),
            ("another profile's read of the same row", versioned, "q", false),
            ("another episode at the same version", serverRow(url: url + "-other", version: 7), "p", false),
            ("the same episode at another version", serverRow(url: url, version: 8), "p", false),
            ("no version: the same stamp", bare, "p", true),
            ("no version: another stamp", serverRow(url: bareUrl, version: nil, clientUpdatedAt: "2026-10-30T10:05:00.000Z"), "p", false),
            ("EDGE: no version and no stamp cannot be the row declined", serverRow(url: bareUrl, version: nil, clientUpdatedAt: nil), "p", false),
        ]
        for (label, reader) in [("in memory", store), ("after a relaunch", makeStore())] {
            for row in rows {
                XCTAssertEqual(reader.isDismissed(row.row, owner: row.owner), row.dismissed, "\(label): \(row.name)")
            }
        }

        store.clearDismissedAdopt(episodeUrl: url, owner: "q")
        XCTAssertTrue(store.isDismissed(versioned, owner: "p"), "another profile's release leaves it")
        store.clearDismissedAdopt(episodeUrl: url, owner: "p")
        XCTAssertFalse(store.isDismissed(versioned, owner: "p"), "its owner's release ends it")
        XCTAssertFalse(makeStore().isDismissed(versioned, owner: "p"), "and it stays ended across a relaunch")
        XCTAssertTrue(makeStore().isDismissed(bare, owner: "p"), "while the other episode's dismissal is untouched")
    }

    /// Case 0 skips a row whose arrival time is over a day old on its own (`adoptServerNowPlayingIntoEmptyPlayer`), so a
    /// dismissal that old has nothing left to do and is dropped, in memory and on reload.
    func test_aDismissedAdopt_agesOutAfterADay() {
        let old = serverRow(url: "https://cdn.example.com/old.mp3", version: 1)
        let recent = serverRow(url: "https://cdn.example.com/recent.mp3", version: 2)
        let store = makeStore()
        store.recordDismissedAdopt(DismissedAdopt(owner: "p", row: old, dismissedAt: Date().addingTimeInterval(-25 * 3_600)))
        store.recordDismissedAdopt(DismissedAdopt(owner: "p", row: recent, dismissedAt: Date().addingTimeInterval(-3_600)))

        let reloaded = makeStore()

        XCTAssertTrue(reloaded.isDismissed(recent, owner: "p"), "inside the day it is kept")
        XCTAssertFalse(reloaded.isDismissed(old, owner: "p"), "past the day it is dropped")
    }

    /// Like the stops, a dismissal is tied to an account's rows and versions: removing a profile drops its own and no other's,
    /// and `clear()` (sign-out, profile switch) forgets every account's.
    func test_removeStops_andClear_dropDismissalsToo() {
        let p = serverRow(url: "https://cdn.example.com/p.mp3", version: 1)
        let q = serverRow(url: "https://cdn.example.com/q.mp3", version: 2)
        let store = makeStore()
        store.recordDismissedAdopt(DismissedAdopt(owner: "p", row: p, dismissedAt: Date()))
        store.recordDismissedAdopt(DismissedAdopt(owner: "q", row: q, dismissedAt: Date()))

        store.removeStops(owner: "p")

        XCTAssertFalse(store.isDismissed(p, owner: "p"), "the removed profile's dismissal is gone")
        XCTAssertTrue(store.isDismissed(q, owner: "q"), "another profile's is not the removed profile's to drop")
        XCTAssertFalse(makeStore().isDismissed(p, owner: "p"), "gone across a relaunch")
        XCTAssertTrue(makeStore().isDismissed(q, owner: "q"), "kept across a relaunch")

        store.clear()

        XCTAssertFalse(store.isDismissed(q, owner: "q"), "clear() forgets every owner's")
        XCTAssertFalse(makeStore().isDismissed(q, owner: "q"), "and stays forgotten across a relaunch")
    }

    // MARK: - The player's store follows the active profile

    func test_thePlayersBaselines_followTheActiveProfile_andAnInjectedStoreIsNeverSwapped() async throws {
        let a = "swap-a-\(UUID().uuidString)", b = "swap-b-\(UUID().uuidString)"
        let saved = UserDefaults.standard.string(forKey: "activeProfileId")
        defer {
            if let saved { UserDefaults.standard.set(saved, forKey: "activeProfileId") }
            else { UserDefaults.standard.removeObject(forKey: "activeProfileId") }
            for p in [a, b] { try? FileManager.default.removeItem(at: PlaybackBaselineStore.fileURL(forProfile: p)) }
        }
        let audio = AudioManager()
        try await audio.awaitQueueRestoration()
        let player = PlayerManager(audioManager: audio, allowsLaunchMigrations: false)
        let url = "https://cdn.example.com/swap.mp3"
        UserDefaults.standard.set(a, forKey: "activeProfileId")
        player.playbackBaselines.recordAgreement(episodeUrl: url, version: 7, completed: false)

        UserDefaults.standard.set(b, forKey: "activeProfileId")
        player.setSyncClient(QueueCASSpy(), deviceId: "d")

        XCTAssertNil(player.playbackBaselines.baseline(for: url), "B would push A's row version")
        XCTAssertEqual(PlaybackBaselineStore(profileId: a).baseline(for: url)?.syncedVersion, 7, "A's agreement stays in A's file")

        let injected = PlaybackBaselineStore(fileURL: tempDir.appendingPathComponent("injected.json"))
        player.playbackBaselines = injected
        UserDefaults.standard.set(a, forKey: "activeProfileId")
        player.setSyncClient(QueueCASSpy(), deviceId: "d")
        XCTAssertTrue(player.playbackBaselines === injected, "EDGE: a store a caller assigned is never swapped")
        player.cancelInFlightPlaybackSync()
    }

    /// An in-launch switch A → B leaves B's baselines exactly as a quit and relaunch under B would: B's own file, and
    /// nothing of A's. An episode B never agreed on then pushes the `0` sentinel, not A's version.
    func test_anInLaunchSwitch_leavesTheNextProfilesBaselines_asARelaunchUnderItWould_andAMissingEntryPushesZero() async throws {
        let a = "relaunch-a-\(UUID().uuidString)", b = "relaunch-b-\(UUID().uuidString)"
        let saved = UserDefaults.standard.string(forKey: "activeProfileId")
        defer {
            if let saved { UserDefaults.standard.set(saved, forKey: "activeProfileId") }
            else { UserDefaults.standard.removeObject(forKey: "activeProfileId") }
            for p in [a, b] { try? FileManager.default.removeItem(at: PlaybackBaselineStore.fileURL(forProfile: p)) }
        }
        let onlyA = "https://cdn.example.com/only-a.mp3", both = "https://cdn.example.com/both.mp3"
        let earlierUnderB = PlaybackBaselineStore(profileId: b)          // what B agreed on in an earlier launch
        earlierUnderB.recordAgreement(episodeUrl: both, version: 4, completed: true)
        earlierUnderB.persist()
        let audio = AudioManager()
        try await audio.awaitQueueRestoration()
        let player = PlayerManager(audioManager: audio, allowsLaunchMigrations: false)
        UserDefaults.standard.set(a, forKey: "activeProfileId")
        player.playbackBaselines.recordAgreement(episodeUrl: onlyA, version: 7, completed: false)
        player.playbackBaselines.recordAgreement(episodeUrl: both, version: 9, completed: false)

        UserDefaults.standard.set(b, forKey: "activeProfileId")
        player.setSyncClient(QueueCASSpy(), deviceId: "d")
        player.cancelInFlightPlaybackSync()

        let relaunched = PlaybackBaselineStore(profileId: b)             // what a relaunch under B reads
        for url in [onlyA, both] {
            XCTAssertEqual(player.playbackBaselines.baseline(for: url)?.syncedVersion, relaunched.baseline(for: url)?.syncedVersion, url)
            XCTAssertEqual(player.playbackBaselines.baseline(for: url)?.syncedCompleted, relaunched.baseline(for: url)?.syncedCompleted, url)
        }
        XCTAssertNil(player.playbackBaselines.baseline(for: onlyA), "nothing of A's is B's")
        XCTAssertEqual(player.playbackBaselines.baseline(for: both)?.syncedVersion, 4, "B's own agreement, not A's 9")

        let accountB = CASMockSyncClient()
        await accountB.setResponse(nil)
        let item = QueueItem(id: "only-a", title: "Only A", podcastTitle: "Show", audioUrl: onlyA, artworkUrl: nil,
                             durationSeconds: 3600, positionSeconds: 120, podcastUrl: "https://example.com/a.xml", pubDate: nil)
        _ = await player.pushPlaybackWithCAS(item: item, positionSec: 120, nowPlaying: false, completed: nil, client: accountB,
                                             eventTime: Date(timeIntervalSince1970: 1_700_000_000), attempt: 1)
        let sent = await accountB.pushes
        XCTAssertEqual(sent.map(\.baseVersion), [0], "an episode B never agreed on pushes the 0 sentinel, never A's 7")
    }

    /// `playback_states` is keyed by account: a version one account's push earned authorises nothing on another's row.
    func test_anAckThatLandsAfterTheProfileChanged_writesNothingIntoTheNextProfilesBaselines() async throws {
        let a = "late-a-\(UUID().uuidString)", b = "late-b-\(UUID().uuidString)"
        let saved = UserDefaults.standard.string(forKey: "activeProfileId")
        defer {
            if let saved { UserDefaults.standard.set(saved, forKey: "activeProfileId") }
            else { UserDefaults.standard.removeObject(forKey: "activeProfileId") }
            for p in [a, b] { try? FileManager.default.removeItem(at: PlaybackBaselineStore.fileURL(forProfile: p)) }
        }
        let audio = AudioManager()
        try await audio.awaitQueueRestoration()
        let player = PlayerManager(audioManager: audio, allowsLaunchMigrations: false)
        let url = "https://cdn.example.com/late-ack.mp3"
        let item = QueueItem(id: "late-ack", title: "Late", podcastTitle: "Show", audioUrl: url, artworkUrl: nil,
                             durationSeconds: 3600, positionSeconds: 120, podcastUrl: "https://example.com/late.xml", pubDate: nil)
        UserDefaults.standard.set(a, forKey: "activeProfileId")
        let accountA = CASMockSyncClient()
        await accountA.setResponse(ProPlaybackSyncResponse(count: 1, accepted: [.init(episodeUrl: url, version: 9)], conflicts: []))
        await accountA.holdNextPush()
        let push = Task {
            await player.pushPlaybackWithCAS(item: item, positionSec: 120, nowPlaying: false, completed: nil, client: accountA,
                                             eventTime: Date(timeIntervalSince1970: 1_700_000_000), attempt: 1)
        }
        var held = false
        for _ in 0..<2_000 where !held { held = await accountA.pushIsHeld; await Task.yield() }
        XCTAssertTrue(held, "precondition: account A's push must be on the wire")

        UserDefaults.standard.set(b, forKey: "activeProfileId")
        player.setSyncClient(QueueCASSpy(), deviceId: "d")
        await accountA.releasePush()
        _ = await push.value

        XCTAssertNil(player.playbackBaselines.baseline(for: url), "account A's row version was recorded as account B's baseline")
        XCTAssertNil(player.playbackBaselines.lastLandedWrite(for: url), "account A's landed stamp was recorded for account B")
        player.cancelInFlightPlaybackSync()
    }
}

extension PlaybackStopEntry {
    /// A stop of `url` that names no position, as the orchestrator, lifecycle, parity and wiring tests seed one.
    static func fixture(owner: String, url: String, at eventTime: Date) -> PlaybackStopEntry {
        PlaybackStopEntry(
            owner: owner,
            item: QueueItem(id: "guid-stopped", title: "Stopped", podcastTitle: "Stopped Show", audioUrl: url, artworkUrl: nil,
                            durationSeconds: 3600, podcastUrl: "https://example.com/stopped-feed.xml", pubDate: nil),
            positionSec: nil, durationSec: 3600, completed: nil, eventTime: eventTime)
    }
}
