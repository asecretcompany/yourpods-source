import XCTest
@testable import YourPods

/// An un-complete must be an *event*, not the shape of an empty row.
///
/// `parseRecentResponse` classified any `/playback/recent` row with
/// `completed == false && positionSec == 0` as a deliberate un-complete, and
/// `applyUncompletedChanges` then cleared `isPlayed` and `listenedSeconds` with no
/// event-time comparison of any kind — its only guard is whether the guid is still
/// sitting in the local completion outbox, which drains the moment the server
/// acknowledges the push.
///
/// The trouble is that `position 0 + completed false` is not a statement of intent.
/// It is also the **default empty state of a row**, and three server paths produce it
/// with nobody having un-completed anything:
///
/// 1. `HideEpisodesBatch` stub rows — written at position 0 with `completed` unset.
/// 2. The gPodder bridge — the server's bridge builds `db.PlaybackState` with
///    `PositionSec` and no `Completed` / `ClientUpdatedAt` at all, so an external
///    server reporting no position lands as exactly this shape. (Verified against
///    the server source: zero occurrences of `ClientUpdatedAt` anywhere in
///    the gpodder package.)
/// 3. Legacy rows written before `client_updated_at` existed.
///
/// So after iOS marks an episode played and the push is acknowledged, any later delta
/// carrying one of those rows silently un-plays it — every sync, not once. Unplayed
/// episodes then re-enter Up Next, which is the reported symptom.
///
/// The discriminator is `clientUpdatedAt`. Both paths that mean it stamp one: the
/// server's `/queue/add` resolves `COALESCE(nil, NOW())`, and `/playback/uncomplete`
/// carries the client's own event time. All three no-intent producers leave it NULL.
/// The server has been sending the field on every row; iOS decoded neither it nor
/// `version`.
///
/// What this rule does NOT cover, stated so it is not mistaken for a general defence:
/// it rejects a row carrying *no* event time. It cannot reject one carrying a *false*
/// event time, because the stamp is exactly what it trusts as evidence of intent.
/// `MarkPlaybackUncompleted` sets `client_updated_at = COALESCE($3, NOW())`, so every
/// un-complete through it is stamped — including one fired by an automated client
/// path with no user behind it. The server team fixed one of those on web (an
/// autopilot firing `/queue/add`). A wrongly-stamped un-complete is a producer-side
/// defect and has to be fixed at the producer; this guard will pass it through.
///
/// That also makes `clientUpdatedAt` the triage discriminator on any future report:
/// NULL on the offending row means a no-intent producer and this guard is operative;
/// non-NULL means a stamping producer and this guard is, by design, not.
///
/// The rule pinned here: **un-complete requires positive evidence of intent.** No
/// event time, no un-complete. This deliberately fails closed — the two error
/// directions are not symmetric. Missing a genuine un-complete leaves an episode
/// marked played that the user restarted elsewhere, and the next real playback event
/// corrects it. Honouring a false one destroys a completion the user earned, and
/// nothing corrects it.
///
/// NOT covered here, and still open: a *genuine* un-complete from device X at time T
/// followed by a mark-played on device Y at T+1 still applies on arrival, because
/// `Episode` stores no local completion timestamp to compare against. That is the
/// pre-existing arrival-time-wins property, and closing it needs a stored property and
/// a migration rather than a parser change.
final class UncompleteRequiresEventTimeTests: XCTestCase {

    private func parse(_ json: String) throws -> (
        actions: [EpisodeAction],
        hidden: [HiddenStateChange],
        completed: [CompletedStateChange],
        uncompleted: [UncompletedStateChange],
        favorited: [FavoriteStateChange],
        versions: [PulledPlaybackVersion],
        serverToken: String?,
        hasMore: Bool
    ) {
        try YourPodsProClient.parseRecentResponse(Data(json.utf8))
    }

    // MARK: - No event time → never an un-complete

    func test_doesNotUncomplete_whenClientUpdatedAtIsAbsent() throws {
        // The gPodder-bridge and legacy-row shape: the key is simply not there.
        let parsed = try parse(#"""
        {"states":[{"podcastUrl":"https://example.com/feed.xml","episodeUrl":"https://example.com/ep1.mp3","positionSec":0,"completed":false}]}
        """#)

        XCTAssertTrue(parsed.uncompleted.isEmpty,
                      "A row with no clientUpdatedAt carries no event. Treating it as a deliberate "
                      + "un-complete is what silently un-plays a finished episode on every sync.")
    }

    func test_doesNotUncomplete_whenClientUpdatedAtIsExplicitlyNull() throws {
        // The HideEpisodesBatch stub shape: the column exists and is NULL.
        let parsed = try parse(#"""
        {"states":[{"podcastUrl":"https://example.com/feed.xml","episodeUrl":"https://example.com/ep1.mp3","positionSec":0,"completed":false,"clientUpdatedAt":null}]}
        """#)

        XCTAssertTrue(parsed.uncompleted.isEmpty,
                      "An explicit null is the same absence of intent as a missing key — a hide stub "
                      + "is born with client_updated_at NULL and keeps it until a client overwrites it.")
    }

    func test_EDGE_doesNotUncomplete_whenClientUpdatedAtIsEmptyString() throws {
        let parsed = try parse(#"""
        {"states":[{"podcastUrl":"https://example.com/feed.xml","episodeUrl":"https://example.com/ep1.mp3","positionSec":0,"completed":false,"clientUpdatedAt":""}]}
        """#)

        XCTAssertTrue(parsed.uncompleted.isEmpty,
                      "An empty string is not an event time. Failing closed on a malformed value is "
                      + "the cheap direction — the expensive direction destroys a completion.")
    }

    // MARK: - A real event time is still honoured

    func test_uncompletes_whenClientUpdatedAtIsPresent() throws {
        // What /queue/add (COALESCE(nil, NOW())) and /playback/uncomplete both produce.
        let parsed = try parse(#"""
        {"states":[{"podcastUrl":"https://example.com/feed.xml","episodeUrl":"https://example.com/ep1.mp3","positionSec":0,"completed":false,"clientUpdatedAt":"2026-08-20T10:15:00.123Z"}]}
        """#)

        XCTAssertEqual(parsed.uncompleted.map(\.guid), ["https://example.com/ep1.mp3"],
                       "A deliberate relisten or re-add must still reach the device — this guard is "
                       + "meant to drop rows with no intent, not to disable the channel.")
    }

    func test_uncompletes_withEventTime_preferringEpisodeGuid() throws {
        let parsed = try parse(#"""
        {"states":[{"podcastUrl":"https://example.com/feed.xml","episodeUrl":"https://example.com/ep1.mp3","episodeGuid":"stable-guid-abc","positionSec":0,"completed":false,"clientUpdatedAt":"2026-08-20T10:15:00.123Z"}]}
        """#)

        XCTAssertEqual(parsed.uncompleted.map(\.guid), ["stable-guid-abc"],
                       "Guid preference is unchanged by the new guard")
    }

    // MARK: - The other channels are untouched

    func test_completedChannelIsUnaffected_byAMissingClientUpdatedAt() throws {
        let parsed = try parse(#"""
        {"states":[{"podcastUrl":"https://example.com/feed.xml","episodeUrl":"https://example.com/ep1.mp3","positionSec":3600,"completed":true}]}
        """#)

        XCTAssertEqual(parsed.completed.count, 1,
                       "The server stays authoritative for completion. Only the un-complete direction "
                       + "needs positive evidence — marking played is the safe direction.")
        XCTAssertTrue(parsed.uncompleted.isEmpty)
    }

    func test_hiddenChannelIsUnaffected_byAMissingClientUpdatedAt() throws {
        let parsed = try parse(#"""
        {"states":[{"podcastUrl":"https://example.com/feed.xml","episodeUrl":"https://example.com/ep1.mp3","positionSec":0,"completed":false,"hidden":true}]}
        """#)

        XCTAssertEqual(parsed.hidden.map(\.hidden), [true],
                       "A hide stub must still deliver its hide — it is only its implied un-complete "
                       + "that was never real.")
        XCTAssertTrue(parsed.uncompleted.isEmpty,
                      "...and this is the exact stub row that has been un-playing episodes.")
    }

    // MARK: - End to end

    func test_Scenario_stubRowAndDeliberateUncompleteInOneDelta() throws {
        // One page carrying both shapes — only the one with intent may apply.
        let parsed = try parse(#"""
        {"states":[
          {"podcastUrl":"https://example.com/feed.xml","episodeUrl":"https://example.com/stub.mp3","episodeGuid":"stub-guid","positionSec":0,"completed":false,"hidden":true},
          {"podcastUrl":"https://example.com/feed.xml","episodeUrl":"https://example.com/real.mp3","episodeGuid":"real-guid","positionSec":0,"completed":false,"clientUpdatedAt":"2026-08-20T10:15:00.123Z"}
        ]}
        """#)

        XCTAssertEqual(parsed.uncompleted.map(\.guid), ["real-guid"],
                       "Exactly the deliberate row applies. The stub in the same page must not ride "
                       + "along on its neighbour's legitimacy.")
        XCTAssertEqual(parsed.hidden.count, 1,
                       "and the stub still delivers the hide it was actually written for")
    }
}
