/// Playback conflict resolution (a version mismatch on a playback push), per the sync contract (iOS side).
///
/// The sync contract replaces the older server-side merge (`GREATEST` on position,
/// event-time branches, the `now_playing` write gate) with per-episode CAS: the client
/// stores the `version` it last agreed with the server on, pushes it as `baseVersion`, and
/// a mismatch comes back as an entry in `conflicts[]` at HTTP 200 — *not* 409, which
/// is queue CAS and a false analogy.
///
/// Everything in this file is the client half of row 4 of the table ("local changed
/// AND server changed"). Rows 1–3 never reach it: they are "do nothing", "adopt", and
/// "push and take the ack". Detection is never computed here — a conflict entry *is*
/// row 4. This type only decides what to do about one.
///
/// Deliberately pure: no `AVPlayer`, no store, no clock, no singletons. This
/// bug class is silent — a wrong `syncedVersion` advance turns "each device keeps its
/// own value" into last-write-wins churn with no error anywhere — so the decision has
/// to be assertable in isolation from the machinery that carries it out.
import XCTest
@testable import YourPods

final class PlaybackReconcilerTests: XCTestCase {

    // MARK: - Helpers

    private func local(
        _ position: Double,
        completed: Bool = false,
        nowPlaying: Bool = false,
        stamped: Bool = true,
        durationSec: Double? = nil
    ) -> PlaybackSnapshot {
        PlaybackSnapshot(
            positionSec: position, completed: completed, nowPlaying: nowPlaying, stamped: stamped, durationSec: durationSec)
    }

    private func server(
        _ position: Double,
        completed: Bool = false,
        nowPlaying: Bool = false,
        version: Int64 = 12
    ) -> ServerPlaybackConflict {
        ServerPlaybackConflict(
            positionSec: position,
            completed: completed,
            nowPlaying: nowPlaying,
            version: version
        )
    }

    /// A baseline that agrees with both sides on `completed`, so the `completed`
    /// rule is inert and the position ladder is what's under test.
    private func baseline(_ version: Int64 = 8, completed: Bool = false) -> PlaybackBaseline {
        PlaybackBaseline(syncedVersion: version, syncedCompleted: completed)
    }

    // MARK: - Position ladder (a)–(d)

    /// (a) within 5s → take the larger, no prompt. A *position* tolerance, not a clock
    /// tolerance: being wrong costs seconds of audio, not divergence.
    func test_ladderA_withinFiveSeconds_takesLarger() {
        // Server larger → the resolved state equals the server's → adopt.
        XCTAssertEqual(
            PlaybackReconciler.resolve(
                local: local(100), baseline: baseline(), server: server(103), strategy: .ask
            ),
            .adoptServer(position: 103, completed: false, version: 12)
        )

        // Local larger → resolved differs from the server → re-push, and the baseline
        // for that push is the version the *conflict* reported, not the stale one.
        XCTAssertEqual(
            PlaybackReconciler.resolve(
                local: local(103), baseline: baseline(), server: server(100), strategy: .ask
            ),
            .rePushLocal(position: 103, completed: false, baseVersion: 12)
        )
    }

    /// EDGE: exactly 5s apart is inside the tolerance; 5.01s is not. The second half runs under Device Wins, where (d)
    /// keeps the device's smaller position: under `.ask` a gap short of 10 s is not asked about either, and takes the
    /// larger as (a) does (see `test_ladderD_underAsk_asksOnlyAboutADivergenceTheServerFiles`).
    func test_ladderA_boundary() {
        XCTAssertEqual(
            PlaybackReconciler.resolve(
                local: local(100), baseline: baseline(), server: server(105), strategy: .ask
            ),
            .adoptServer(position: 105, completed: false, version: 12),
            "5.0s apart must resolve inside (a), not fall through to the prompt"
        )
        XCTAssertEqual(
            PlaybackReconciler.resolve(
                local: local(100), baseline: baseline(), server: server(105.01), strategy: .deviceWins
            ),
            .rePushLocal(position: 100, completed: false, baseVersion: 12),
            "beyond the tolerance with neither side playing falls through to (d), where the strategy decides"
        )
    }

    /// (b) exactly one side playing → the playing side wins, silently.
    func test_ladderB_playingSideWins_silently() {
        XCTAssertEqual(
            PlaybackReconciler.resolve(
                local: local(100, nowPlaying: true), baseline: baseline(),
                server: server(900), strategy: .ask
            ),
            .rePushLocal(position: 100, completed: false, baseVersion: 12)
        )
        // A stop takes the playing side's position and re-asserts its own flag: the row still says
        // now-playing, so taking it wholesale would not be an agreement.
        XCTAssertEqual(
            PlaybackReconciler.resolve(
                local: local(100), baseline: baseline(),
                server: server(900, nowPlaying: true), strategy: .ask
            ),
            .rePushLocal(position: 900, completed: false, baseVersion: 12)
        )
    }

    /// (c) both playing → each device keeps its own value. No prompt, no re-push, and
    /// critically **no version advance**: advance here and the next push matches, the
    /// write lands, and "each keeps its own" becomes LWW churn between two players.
    func test_ladderC_bothPlaying_keepsLocalAndAdvancesNothing() {
        XCTAssertEqual(
            PlaybackReconciler.resolve(
                local: local(100, nowPlaying: true), baseline: baseline(),
                server: server(900, nowPlaying: true), strategy: .ask
            ),
            .keepLocalSilently
        )
    }

    /// (c) is not "stop pushing" — the next cycle's ordinary push still goes out with
    /// the same stale baseline and conflicts again. That repeat is a silent no-op, so
    /// it must resolve identically however many times it recurs.
    func test_ladderC_repeatsIdentically_isNotAnErrorPath() {
        let repeated = (0..<3).map { i in
            PlaybackReconciler.resolve(
                local: local(100 + Double(i) * 30, nowPlaying: true),
                baseline: baseline(),
                server: server(900 + Double(i) * 30, nowPlaying: true, version: 12 + Int64(i)),
                strategy: .ask
            )
        }
        XCTAssertEqual(repeated, [.keepLocalSilently, .keepLocalSilently, .keepLocalSilently])
    }

    /// (d) neither playing → `syncConflictStrategy` decides. The prompt fires *only*
    /// here: two idle devices genuinely disagreeing, which is the case the user asked
    /// to be asked about.
    func test_ladderD_neitherPlaying_honoursStrategy() {
        let cases: [(SyncStrategy, PlaybackResolution)] = [
            (.serverWins, .adoptServer(position: 900, completed: false, version: 12)),
            (.deviceWins, .rePushLocal(position: 100, completed: false, baseVersion: 12)),
            (.ask, .prompt(localPosition: 100, serverPosition: 900)),
        ]
        for (strategy, expected) in cases {
            XCTAssertEqual(
                PlaybackReconciler.resolve(
                    local: local(100), baseline: baseline(), server: server(900), strategy: strategy
                ),
                expected,
                "strategy \(strategy) must resolve to \(expected)"
            )
        }
    }

    /// (d) under `.ask` asks only about a divergence the server files a `sync_conflicts` row for (the server's
    /// `db.PositionsConflict`): at least 10 s apart (`conflictGapSeconds`), and not both past 95% of a duration
    /// over 60 s. That row is what lets the sheet resolve the prompt by naming a side. Short of
    /// it, `.ask` takes the larger, as (a) does. The duration is the one the push sent, as on the server, and without one
    /// there is no "finished". The other strategies never prompt, so the bar leaves them alone.
    func test_ladderD_underAsk_asksOnlyAboutADivergenceTheServerFiles() {
        let rows: [(name: String, local: PlaybackSnapshot, server: Double, strategy: SyncStrategy, expected: PlaybackResolution)] = [
            ("7 s apart, the server ahead", local(100), 107, .ask,
             .adoptServer(position: 107, completed: false, version: 12)),
            ("9.99 s apart, the device ahead", local(109.99), 100, .ask,
             .rePushLocal(position: 109.99, completed: false, baseVersion: 12)),
            ("exactly 10 s apart", local(100), 110, .ask,
             .prompt(localPosition: 100, serverPosition: 110)),
            ("both past 95% of the hour", local(3500, durationSec: 3600), 3550, .ask,
             .adoptServer(position: 3550, completed: false, version: 12)),
            ("one side short of 95%", local(3000, durationSec: 3600), 3550, .ask,
             .prompt(localPosition: 3000, serverPosition: 3550)),
            ("both near the end of a duration the push did not send", local(3500), 3550, .ask,
             .prompt(localPosition: 3500, serverPosition: 3550)),
            ("both near the end of a zero duration", local(3500, durationSec: 0), 3550, .ask,
             .prompt(localPosition: 3500, serverPosition: 3550)),
            ("7 s apart under Device Wins", local(100), 107, .deviceWins,
             .rePushLocal(position: 100, completed: false, baseVersion: 12)),
        ]
        for row in rows {
            XCTAssertEqual(
                PlaybackReconciler.resolve(
                    local: row.local, baseline: baseline(), server: server(row.server), strategy: row.strategy
                ),
                row.expected,
                row.name
            )
        }
    }

    // MARK: - `completed` resolves first, and independently of position

    /// The sync contract's worked example: the device is playing at 12:04, the user
    /// marks the episode played on web. `completed` is attributed to web (the device
    /// never touched the flag) while position stays local via (b). The result is a
    /// combination neither device held — intended. Under the position ladder alone,
    /// (b) would have taken the whole server state and the mark-played would have
    /// vanished with no error.
    func test_completed_serverFlipped_survivesAPositionWinByTheDevice() {
        XCTAssertEqual(
            PlaybackReconciler.resolve(
                local: local(724, completed: false, nowPlaying: true),
                baseline: baseline(completed: false),
                server: server(2167.4, completed: true),
                strategy: .ask
            ),
            .rePushLocal(position: 724, completed: true, baseVersion: 12),
            "the device keeps playing at 12:04 AND the episode leaves Up Next"
        )
    }

    /// The mirror: the device marks played while another device is playing. Position
    /// adopts the playing side via (b), but the deliberate flag is never what gets
    /// discarded — so the resolved state differs from the server's and must be pushed.
    func test_completed_localFlipped_survivesAPositionWinByTheServer() {
        XCTAssertEqual(
            PlaybackReconciler.resolve(
                local: local(724, completed: true),
                baseline: baseline(completed: false),
                server: server(2167.4, completed: false, nowPlaying: true),
                strategy: .ask
            ),
            .rePushLocal(position: 2167.4, completed: true, baseVersion: 12)
        )
    }

    /// Both sides agree on `completed` → the rule is inert and must not perturb the
    /// ladder, including when both are already `true`. The server side is not playing (a stop against a playing row
    /// re-asserts its flag), so the ladder's server win is decided by the strategy.
    func test_completed_agreeing_leavesTheLadderAlone() {
        XCTAssertEqual(
            PlaybackReconciler.resolve(
                local: local(100, completed: true), baseline: baseline(completed: true),
                server: server(900, completed: true, nowPlaying: false), strategy: .serverWins
            ),
            .adoptServer(position: 900, completed: true, version: 12)
        )
    }

    // MARK: - Version bookkeeping

    /// An adopt is the only outcome that advances `syncedVersion` off the conflict
    /// payload, and it advances it to the version the server reported.
    func test_adopt_carriesTheServerVersion() {
        guard case let .adoptServer(_, _, version) = PlaybackReconciler.resolve(
            local: local(100), baseline: baseline(), server: server(900, version: 77),
            strategy: .serverWins
        ) else { return XCTFail("expected an adopt") }
        XCTAssertEqual(version, 77)
    }

    /// A local win re-pushes with `baseVersion` = the version from the *conflict*
    /// payload — a version learned from a conflict is a valid baseline for exactly
    /// that resolving push and nothing else. `syncedVersion` advances on its ack, not
    /// here, which is why no resolution carries a "new synced version" for local wins.
    func test_localWin_rePushesWithTheConflictReportedVersion() {
        guard case let .rePushLocal(_, _, baseVersion) = PlaybackReconciler.resolve(
            local: local(100), baseline: baseline(8), server: server(900, version: 77),
            strategy: .deviceWins
        ) else { return XCTFail("expected a re-push") }
        XCTAssertEqual(baseVersion, 77, "must not re-push the stale baseline it already lost with")
    }

    /// The client rule plus the wire contract: unknown ⇒ send `0`, which is distinguishable
    /// from an omitted `baseVersion` (legacy last-write-wins) on the wire.
    func test_baseVersionForPush_unknownBaselineSendsZeroSentinel() {
        XCTAssertEqual(PlaybackReconciler.baseVersionForPush(baseline: nil), 0)
        XCTAssertEqual(
            PlaybackReconciler.baseVersionForPush(baseline: baseline(8)), 8
        )
    }

    // MARK: - No baseline ⇒ no prompt (matrix cases 4 and 6)

    /// A conflict on a push that carried `baseVersion: 0` is not a real row 4: the
    /// client has never agreed with the server on this episode, so "both sides changed
    /// since the baseline" is an unfounded claim and a prompt asserting it lies to the
    /// user. Asserted as zero-prompt rather than by resolved value: only the absence of
    /// a prompt is settled here. Which side wins `completed` is deliberately left
    /// unpinned, so both sides are held equal in this fixture.
    func test_noBaseline_neverPrompts_evenUnderAskStrategy() {
        let resolution = PlaybackReconciler.resolve(
            local: local(100), baseline: nil, server: server(2167.4), strategy: .ask
        )
        XCTAssertEqual(
            resolution,
            .adoptServer(position: 2167.4, completed: false, version: 12),
            "an upgrading install must not meet this work as a prompt storm on first launch"
        )
    }

    /// The other direction of step (0): a device that genuinely listened offline keeps
    /// its own larger position instead of losing it to the server's high-water mark.
    func test_noBaseline_localAhead_keepsLocalPosition() {
        XCTAssertEqual(
            PlaybackReconciler.resolve(
                local: local(2400), baseline: nil, server: server(2167.4), strategy: .ask
            ),
            .rePushLocal(position: 2400, completed: false, baseVersion: 12)
        )
    }

    // MARK: - An absent local position is the server's

    /// A push without `positionSec` asserts nothing about the playhead: the device could not
    /// say when it observed one. Whatever the ladder step or the strategy, the position it
    /// resolves to is the server's. Only `completed` can still be the device's to win.
    func test_absentLocalPosition_resolvesToTheServersPosition() {
        let unclaimed = PlaybackSnapshot(positionSec: nil, completed: false, nowPlaying: false)
        let unclaimedButFinished = PlaybackSnapshot(positionSec: nil, completed: true, nowPlaying: false)
        let rows: [(name: String, local: PlaybackSnapshot, server: ServerPlaybackConflict,
                    baseline: PlaybackBaseline?, strategy: SyncStrategy, expected: PlaybackResolution)] = [
            ("neither playing, Ask", unclaimed, server(900), baseline(), .ask,
             .adoptServer(position: 900, completed: false, version: 12)),
            ("neither playing, Device Wins", unclaimed, server(900), baseline(), .deviceWins,
             .adoptServer(position: 900, completed: false, version: 12)),
            // The server's position, and the stop's own flag re-asserted against a row that still plays.
            ("server playing", unclaimed, server(900, nowPlaying: true), baseline(), .deviceWins,
             .rePushLocal(position: 900, completed: false, baseVersion: 12)),
            ("no baseline", unclaimed, server(900), nil, .ask,
             .adoptServer(position: 900, completed: false, version: 12)),
            ("the device's finish still wins", unclaimedButFinished, server(900), baseline(), .ask,
             .rePushLocal(position: 900, completed: true, baseVersion: 12)),
        ]
        for row in rows {
            XCTAssertEqual(
                PlaybackReconciler.resolve(local: row.local, baseline: row.baseline, server: row.server, strategy: row.strategy),
                row.expected,
                row.name
            )
        }
    }

    // MARK: - A stop is a write about the flag

    /// A stop (`nowPlaying: false`) answered by a row that still shows the episode as
    /// now-playing is never an agreement, whatever position and `completed` say. An adopt would leave the row playing
    /// for every device, and `applyPlaybackAdopt` drops it anyway (nothing is loaded after a stop, another episode is
    /// after a switch-away), so nothing would record the stop. The position still follows the ladder and the
    /// strategy; the stop re-asserts only its flag, with the conflict's version.
    ///
    /// An unstamped stop (no `clientUpdatedAt`) never re-asserts: the versioned arm would land its NULL stamp verbatim.
    /// It settles as before. Those two rows and the not-now-playing control are green by design.
    func test_stop_againstAServerStillShowingNowPlaying_isNeverAnAgreement() {
        let flagsOnlyStop = PlaybackSnapshot(positionSec: nil, completed: false, nowPlaying: false)
        let unstampedFlagsOnlyStop = PlaybackSnapshot(positionSec: nil, completed: false, nowPlaying: false, stamped: false)
        let rows: [(name: String, local: PlaybackSnapshot, baseline: PlaybackBaseline?, server: ServerPlaybackConflict,
                    strategy: SyncStrategy, expected: PlaybackResolution)] = [
            ("ladder (b), positioned stop", local(100), baseline(), server(900, nowPlaying: true), .ask,
             .rePushLocal(position: 900, completed: false, baseVersion: 12)),
            ("ladder (a), within tolerance", local(898), baseline(), server(900, nowPlaying: true), .ask,
             .rePushLocal(position: 900, completed: false, baseVersion: 12)),
            ("flags-only stop", flagsOnlyStop, baseline(), server(900, nowPlaying: true), .deviceWins,
             .rePushLocal(position: 900, completed: false, baseVersion: 12)),
            ("no baseline, step (0)", local(100), nil, server(2167.4, nowPlaying: true), .ask,
             .rePushLocal(position: 2167.4, completed: false, baseVersion: 12)),
            ("control: a server not now-playing is still an agreement", local(898), baseline(), server(900), .ask,
             .adoptServer(position: 900, completed: false, version: 12)),
            ("unstamped positioned stop settles as before", local(100, stamped: false), baseline(),
             server(900, nowPlaying: true), .ask,
             .adoptServer(position: 900, completed: false, version: 12)),
            ("unstamped flags-only stop settles as before", unstampedFlagsOnlyStop, baseline(),
             server(900, nowPlaying: true), .deviceWins,
             .adoptServer(position: 900, completed: false, version: 12)),
        ]
        for row in rows {
            XCTAssertEqual(
                PlaybackReconciler.resolve(local: row.local, baseline: row.baseline, server: row.server, strategy: row.strategy),
                row.expected,
                row.name
            )
        }
    }
}
