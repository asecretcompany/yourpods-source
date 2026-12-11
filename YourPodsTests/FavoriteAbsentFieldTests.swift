import XCTest
import SwiftData
@testable import YourPods

/// Absence is not a false.
///
/// Favorites sync is Pro-gated, and the gate is the *field itself*:
/// `/playback/recent` cannot 402 (it is sync-tier), so the server's only way to
/// withhold favorites from a non-Pro or lapsed account is to omit the key. Per
/// The sync contract, verified against the running handler:
///
///   tier=pro    every row carries `favorited`, including an explicit `false`
///   tier=sync   the key is absent from every row — never present-and-false
///
/// So `favorited: false` means "the user unstarred this", while an absent field
/// means "we are not telling you". Collapsing them empties the user's Favorites
/// list on their own device the first time they sync after a lapse — no action
/// on their part, and no way to tell it happened.
///
/// ⚠️ These tests drive `parseRecentResponse`, not `applyFavoriteChanges([])`.
/// An earlier version of this class asserted the contract by passing an empty
/// array to the apply layer, whose first line is `guard !changes.isEmpty else
/// { return }` — so it named the function and executed none of it, and stayed
/// green under a mutant that collapsed every change to "unstar". A test for a
/// decode contract has to reach the decode.
///
/// ⚠️ The same flag ships as `isFavorited` on `/feed`, `/podcast`, `/library`
/// and `/episodes/favorites`, where it is `omitempty` and absent DOES mean
/// false. Do not share a decoder across the two surfaces.
@MainActor
final class FavoriteAbsentFieldTests: XCTestCase {

    private var container: ModelContainer!
    private var context: ModelContext!
    private var podcastManager: PodcastManager!

    override func setUp() async throws {
        try await super.setUp()
        UserDefaults.standard.removeObject(forKey: "favoriteEpisodeGuids")
        let config = ModelConfiguration(isStoredInMemoryOnly: true)
        container = try ModelContainer(for: Podcast.self, Episode.self, configurations: config)
        context = container.mainContext
        podcastManager = PodcastManager(modelContext: context)
    }

    override func tearDown() async throws {
        UserDefaults.standard.removeObject(forKey: "favoriteEpisodeGuids")
        podcastManager = nil
        context = nil
        container = nil
        try await super.tearDown()
    }

    // MARK: - Fixtures
    //
    // The three-row shape the server was actually seeded with when this contract
    // was verified: one starred, one starred-then-cleared, one never starred.
    // The only difference between the tiers is whether `favorited` is present.

    private static func row(guid: String, favorited: Bool?) -> String {
        let flag = favorited.map { ", \"favorited\": \($0)" } ?? ""
        return """
        { "podcastUrl": "https://example.com/pod1", \
        "episodeUrl": "https://example.com/\(guid).mp3", \
        "episodeGuid": "\(guid)", "positionSec": 120, "durationSec": 3600, \
        "nowPlaying": false\(flag) }
        """
    }

    private static func response(_ rows: [String]) -> Data {
        Data("""
        { "states": [\(rows.joined(separator: ","))], "timestamp": "2026-08-31T12:00:00Z" }
        """.utf8)
    }

    /// What a Pro account receives: the field on every row, both values present.
    private static var proTierResponse: Data {
        response([row(guid: "starred", favorited: true),
                  row(guid: "was-starred-then-cleared", favorited: false),
                  row(guid: "never-starred", favorited: false)])
    }

    /// What a non-Pro or lapsed account receives: the same three rows, with the
    /// key withheld from every one of them.
    private static var syncTierResponse: Data {
        response([row(guid: "starred", favorited: nil),
                  row(guid: "was-starred-then-cleared", favorited: nil),
                  row(guid: "never-starred", favorited: nil)])
    }

    // MARK: - Decode layer: where the contract lives

    /// The lapsed-account payload. Three rows, no opinion about any of them.
    func test_absentField_emitsNoFavoriteChangeAtAll() throws {
        let parsed = try YourPodsProClient.parseRecentResponse(Self.syncTierResponse)

        XCTAssertEqual(parsed.actions.count, 3, "the rows themselves still decode")
        XCTAssertTrue(parsed.favorited.isEmpty,
                      "A row with no `favorited` key produced a favorite change. Absent is "
                      + "the server's only way to withhold favorites from a non-Pro account, "
                      + "so manufacturing a change here empties the user's list on lapse.")
    }

    /// The counter-case, and the reason the one above is not simply "never emit
    /// anything": an explicit `false` is a real unstar and must propagate.
    func test_explicitValues_emitChangesCarryingThatValue() throws {
        let parsed = try YourPodsProClient.parseRecentResponse(Self.proTierResponse)

        XCTAssertEqual(parsed.favorited.count, 3,
                       "a Pro response states every row's truth — all three carry the field")

        let byGuid = Dictionary(uniqueKeysWithValues: parsed.favorited.map { ($0.guid, $0.favorited) })
        XCTAssertEqual(byGuid["starred"], true)
        XCTAssertEqual(byGuid["was-starred-then-cleared"], false,
                       "An explicit unstar from another device did not survive the decode. "
                       + "Absent and false must stay distinguishable in BOTH directions.")
        XCTAssertEqual(byGuid["never-starred"], false)
    }

    /// A single response may mix stated and unstated rows; the decode must split
    /// them per row rather than deciding once for the page.
    func test_mixedRows_emitOnlyWhereTheServerSpoke() throws {
        let json = Self.response([Self.row(guid: "stated-true", favorited: true),
                                  Self.row(guid: "stated-false", favorited: false),
                                  Self.row(guid: "unstated", favorited: nil)])

        let parsed = try YourPodsProClient.parseRecentResponse(json)

        XCTAssertEqual(parsed.favorited.count, 2, "exactly the two rows that carried the field")
        XCTAssertFalse(parsed.favorited.contains { $0.guid == "unstated" },
                       "An unstated row was given an opinion it never carried.")
    }

    // MARK: - Decode → apply: the damage path, end to end

    /// The regression this class exists for, driven the whole way: a local star,
    /// then a sync as a lapsed account. The star must still be there.
    ///
    /// This is the version that catches an absent→false collapse *anywhere* in
    /// the chain, because the payload is what a lapsed account really receives
    /// rather than an empty array chosen by the test.
    func test_lapsedAccountSync_leavesLocalStarsUntouched() throws {
        let sync: EpisodeActionSyncService = podcastManager.episodeActionSync
        sync.setFavorite(guid: "starred", favorited: true)

        let parsed = try YourPodsProClient.parseRecentResponse(Self.syncTierResponse)
        sync.applyFavoriteChanges(parsed.favorited, origin: .serverDelta)

        XCTAssertTrue(sync.isFavorite(guid: "starred"),
                      "Syncing as a lapsed account cleared a local star — the Favorites list "
                      + "empties itself on downgrade.")
    }

    /// An unstar on another device propagates — and touches only the row it names.
    ///
    /// The bystander is load-bearing: without it, this test is satisfied by any
    /// implementation that unstars everything, which is precisely the bug.
    func test_explicitFalse_clearsOnlyTheRowItNames() throws {
        let sync: EpisodeActionSyncService = podcastManager.episodeActionSync
        sync.setFavorite(guid: "was-starred-then-cleared", favorited: true)
        sync.setFavorite(guid: "bystander", favorited: true)

        let json = Self.response([Self.row(guid: "was-starred-then-cleared", favorited: false)])
        let parsed = try YourPodsProClient.parseRecentResponse(json)
        sync.applyFavoriteChanges(parsed.favorited, origin: .serverDelta)

        XCTAssertFalse(sync.isFavorite(guid: "was-starred-then-cleared"),
                       "An explicit unstar from another device did not propagate.")
        XCTAssertTrue(sync.isFavorite(guid: "bystander"),
                      "Unstarring one episode cleared an unrelated one — the apply path is "
                      + "treating a delta page as the complete set. The server emits the "
                      + "field per row, not per change, so this would compound every sync.")
    }

    /// A star arriving from the server must land, not merely fail to be cleared.
    func test_starFromAnotherDevice_arrives() throws {
        let sync: EpisodeActionSyncService = podcastManager.episodeActionSync
        XCTAssertFalse(sync.isFavorite(guid: "starred"))

        let parsed = try YourPodsProClient.parseRecentResponse(
            Self.response([Self.row(guid: "starred", favorited: true)]))
        sync.applyFavoriteChanges(parsed.favorited, origin: .serverDelta)

        XCTAssertTrue(sync.isFavorite(guid: "starred"),
                      "A star made on web never reached this device — inbound favorites is "
                      + "wired to nothing.")
    }

    // MARK: - Durability

    /// The star has no model column to fall back on, so the persisted set is
    /// the only thing carrying it across a quit.
    func test_favoritesSurviveAReload() {
        let sync: EpisodeActionSyncService = podcastManager.episodeActionSync
        sync.applyFavoriteChanges([
            FavoriteStateChange(guid: "durable-guid", favorited: true)
        ], origin: .serverDelta)

        // Simulate a cold launch: drop the in-memory set, restore from disk.
        sync.setFavorite(guid: "durable-guid", favorited: false)
        sync.loadFavoriteGuids()

        XCTAssertTrue(sync.isFavorite(guid: "durable-guid"),
                      "Favorites did not survive a reload. Unlike hidden-ness, this state "
                      + "never had an `isPlayed` column accidentally backing it up.")
    }
}

/// The channel must have a consumer.
///
/// This is the guard for the defect that produced this file's rewrite: favorites
/// shipped with a working outbound push, a correct decode, a correct apply
/// function — and nothing connecting the last two. `applyFavoriteChanges` had
/// exactly one caller, the local star toggle, so a star made on web reached the
/// device's memory and stopped there. Every unit test passed throughout.
///
/// It is the same class as `loadHiddenGuids`, which shipped with no caller at all
/// for months while every hidden episode came back at the next launch. A function
/// that is correct and uncalled looks identical to a working feature from inside
/// the test suite, which is why this one is checked by reading the wiring.
///
/// The Pro orchestrator cannot be driven end to end here (it needs a live client,
/// a real store and a signed-in Pro account), so the two call sites are read out
/// of the source the way `HiddenChangePropagationWiringTests` reads its own.
final class FavoriteInboundWiringTests: XCTestCase {

    private static var orchestratorSourceURL: URL {
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()   // YourPodsTests/
            .deletingLastPathComponent()   // repo root
            .appendingPathComponent("YourPods/YourPods/Services/Sync/ProSyncOrchestrator.swift")
    }

    func test_bothProSyncPathsApplyTheInboundFavoriteChannel() throws {
        let source = try String(contentsOf: Self.orchestratorSourceURL, encoding: .utf8)

        func occurrences(_ needle: String) -> Int {
            source.components(separatedBy: needle).count - 1
        }

        // This guard used to require the favorite calls to appear exactly TWICE — one per
        // sync path, back when the two paths each carried their own copy of the apply
        // block. That proxy expired: the window-apply was extracted into one shared
        // `applyPulledWindowAndCommitCursor` called from both paths, so the behaviour is
        // preserved (and de-duplicated) while the count legitimately fell to one. Counting
        // copies was never the invariant; PARITY WITH HIDDEN STATE was — that is what the
        // original failure message actually argued. So assert that instead, which holds
        // whether the paths are duplicated or shared.
        XCTAssertEqual(
            occurrences("applyFavoriteChanges"), occurrences("applyHiddenChanges"),
            "Favorites must be applied wherever hidden state is — hidden appears "
            + "\(occurrences("applyHiddenChanges"))×, favorites \(occurrences("applyFavoriteChanges"))×. "
            + "This feature shipped push-only once already: the decode was right, the apply was "
            + "right, and nothing called one from the other."
        )
        // The channel reaches the applier through the window each pull captures (a pull
        // landing during the outbox drain must not swap it out — see `PulledWindow`), so
        // the read is `window.favorite`, and the window must be built from the decoded
        // channel.
        XCTAssertGreaterThan(
            occurrences("window.favorite"), 0,
            "The inbound favorite channel is never read."
        )
        let service = try String(contentsOf: Self.orchestratorSourceURL
            .deletingLastPathComponent()
            .appendingPathComponent("EpisodeActionSyncService.swift"), encoding: .utf8)
        XCTAssertTrue(service.contains("favorite: lastFetchedFavoriteChanges"),
                      "The pulled window does not carry the inbound favorite channel.")

        // And the structural half the count was standing in for: every sync path must route
        // through the shared applier, or a future path could skip the channel entirely.
        for path in ["syncBackground", "syncForeground"] {
            let body = source.components(separatedBy: "private func \(path)(")
            XCTAssertEqual(body.count, 2, "expected exactly one \(path)")
            XCTAssertTrue(
                body[1].contains("applyPulledWindowAndCommitCursor("),
                "\(path) must apply the pulled window through the shared applier — that is "
                + "what makes the hidden and favorite channels reach both paths from one place"
            )
        }
    }

    /// The decode side of the same wire: a channel the client never surfaces
    /// cannot be applied no matter how the orchestrator is written.
    func test_theProClientSurfacesTheFavoriteChannel() throws {
        let clientURL = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .appendingPathComponent("YourPods/YourPods/Networking/YourPodsProClient.swift")
        let source = try String(contentsOf: clientURL, encoding: .utf8)

        XCTAssertTrue(
            source.contains("let favorited: Bool?"),
            "`favorited` is not decoded as an optional. A non-optional Bool defaults an absent "
            + "field to false, which is the lapsed-account wipe this file's other tests describe "
            + "— and it would make every one of them pass while doing it."
        )
        XCTAssertTrue(
            source.contains("favoriteChanges: parsed.favorited"),
            "The parsed favorite channel is not forwarded out of the network call, so the "
            + "orchestrator has nothing to apply."
        )
    }
}
