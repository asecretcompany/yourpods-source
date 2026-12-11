import Foundation
import OSLog

/// `POST /playback/sync` response consumption.
///
/// `PlaybackReconciler` decides what to do about one conflict. This reads a whole
/// response, applies the reconciler per conflict, and owns the **version bookkeeping** —
/// which is the half that fails silently.
///
/// One rule governs everything here: **`syncedVersion` advances on an ack or on an adopt,
/// never on receipt of a `conflicts[]` entry**, and on an ack only when the row it names holds
/// what this device pushed (an ack whose `nowPlaying` differs was kept out by another device). A conflict reports a value the server holds
/// and this device has not accepted. Record it as agreement and the next ordinary push
/// carries a matching baseline, the server commits, and "each device keeps its own
/// value" degrades to last-write-wins — with no error, no failed request, and nothing in
/// the log to find weeks later when the position is wrong.
///
/// The work it emits is deliberately data, not effects: the caller does the writing, the
/// re-pushing, and the prompting. That keeps the decision — the part that is silent when
/// wrong — assertable without a network, a store, or an `AVPlayer`.
@MainActor
enum PlaybackSyncCoordinator {

    private static let logger = Logger(subsystem: "com.yourpods", category: "sync")

    /// CAS retry terminates in the table — adopt or prompt — never in an unconditional
    /// write and never in a spin. The queue's retry ends at `baseVersion: nil`, a
    /// lost-update valve that is acceptable for ordering and is exactly the silent clobber
    /// this exists to prevent for position.
    static let maxAttempts = 3

    // MARK: - Emitted work

    /// Take the server's values locally.
    ///
    /// The baseline is NOT advanced by the time this is emitted — `version` is carried
    /// so the CALLER can record the agreement itself, after its own guard confirms the
    /// adopt actually lands (`PlayerManager.applyPlaybackAdopt`'s `currentItem` check can
    /// still discard it). Recording here, before that guard runs, could claim an agreement
    /// for a value this device provably never took.
    struct Adopt: Equatable {
        let episodeUrl: String
        let position: Double
        let completed: Bool
        let version: Int64
    }

    /// The device won. Push these values with this `baseVersion` — valid for the resolving
    /// push and nothing else. The baseline advances only when that push is acked.
    struct RePush: Equatable {
        let episodeUrl: String
        let position: Double
        let completed: Bool
        let baseVersion: Int64
    }

    /// Ladder (d) under `.ask`. Becomes one row in the batched conflict sheet — N conflicts
    /// in a cycle open one sheet with a list, not N sheets.
    struct Prompt: Equatable {
        let episodeUrl: String
        let localPosition: Double
        let serverPosition: Double
    }

    struct Outcome: Equatable {
        var adopts: [Adopt] = []
        var rePushes: [RePush] = []
        var prompts: [Prompt] = []

        var isEmpty: Bool { adopts.isEmpty && rePushes.isEmpty && prompts.isEmpty }
    }

    // MARK: - Entry point

    /// - Parameters:
    ///   - pushed: what this cycle asserted, keyed by `episodeUrl` **exactly as sent**.
    ///     This is the local side of row 4: the state we claimed, not whatever the player
    ///     has drifted to since, so the resolution is deterministic for the request it
    ///     answers. Drift is the next cycle's problem, and the next cycle will see it.
    ///   - attempt: 1 for the ordinary push; incremented per resolving re-push.
    ///   - pushedVersioned: whether the push carried a `baseVersion`. Only then is an ack's `positionSec` an instruction to
    ///     adopt (sync-3b). On the versionless arm the ack's position is `GREATEST(stored, pushed)` when the push is strictly
    ///     older than the row or says `nowPlaying:false` against a row that is still now-playing (every versionless pause
    ///     after our own play ticks), so it can be HIGHER than anything the listener did; adopting it would throw the
    ///     playhead forward past a scrub. A versionless ack is recorded exactly as it was before sync-3.
    static func apply(
        response: ProPlaybackSyncResponse,
        pushed: [String: PlaybackSnapshot],
        strategy: SyncStrategy,
        store: PlaybackBaselineStore,
        attempt: Int,
        pushedVersioned: Bool
    ) -> Outcome {
        var outcome = Outcome()

        for ack in response.accepted {
            // The server echoes `episodeUrl` byte-for-byte (rule 5). If it does not map to
            // something this cycle pushed, the echo did not round-trip and there is no
            // honest `completed` to record — and a guessed one corrupts the attribution
            // that resolves the *next* `completed` divergence.
            guard let local = pushed[ack.episodeUrl] else {
                logger.error("Ack for un-pushed episodeUrl (echo mismatch), skipping baseline: \(ack.episodeUrl, privacy: .public)")
                continue
            }
            // Prefer the server's report of what the row ended up with.
            // Every push reaching this function carries a baseVersion, and a versioned
            // write is verbatim — so the asserted flag IS the landed one here, and the
            // fallback is exact. Taking the server's answer when it offers one keeps that
            // true by construction rather than by an argument about which arm ran, and
            // covers a server that has the field against a push that turns out not to be
            // verbatim after all.
            let completed = ack.completed ?? local.completed

            // The same holds for POSITION since server build 2026.10.352: a
            // versioned push whose event time is strictly older than the row's is ACCEPTED, the
            // version bumps, and the row keeps the position it had. "A client whose pushed
            // position differs from the ack's adopts the ack's position and records the episode
            // clean" (not optional). Recording agreement at the new version while keeping
            // this device's different position is the silent split: the next push carries the
            // matching baseline, is accepted again, and bumps the version under every other
            // device's baseline.
            //
            // So a differing position is an Adopt, and — as for a conflict's adopt — the
            // agreement is recorded by the caller once the adopt actually lands: the
            // loaded-episode and busy guards in `applyPlaybackAdopt` can still discard it, and
            // then the baseline stays put, so the next push conflicts and goes through the
            // ladder instead of agreeing to a value this device never took. "Differs" is by more
            // than the ladder's own position tolerance. Absent means no opinion, and a push that
            // asserted no position has nothing to differ from.
            //
            // `strategy` is deliberately not consulted: the server's rules make this adopt mandatory under
            // every `syncConflictStrategy`, `deviceWins` included. Only `conflicts[]` go through the strategy ladder below.
            if pushedVersioned, let ackPosition = ack.positionSec, ackPosition.isFinite,
               let pushedPosition = local.positionSec,
               abs(ackPosition - pushedPosition) > PlaybackReconciler.positionToleranceSeconds {
                outcome.adopts.append(Adopt(
                    episodeUrl: ack.episodeUrl, position: ackPosition, completed: completed, version: ack.version))
                continue
            }
            // Record the ack's version as the baseline only when the device applies the acked row's state (adopts it);
            // otherwise keep the prior baseline. An ack whose
            // `nowPlaying` is not what this push asserted names a row this device does not hold: a stop kept out by a newer
            // claim from another device (`true`), or a claim kept out by a newer stop (`false`). Recorded, its version would
            // let this device's next push land verbatim over the other device's state, and the echo check would read the row as this
            // device's own echo (`EpisodeActionSyncService.isOwnPlaybackEcho`). An absent `nowPlaying` (an older
            // server) is no opinion and is recorded as before. Retiring an owed stop keys off the response, not off this.
            if let ackNowPlaying = ack.nowPlaying, ackNowPlaying != local.nowPlaying {
                logger.info("Ack v\(ack.version) reads nowPlaying=\(ackNowPlaying) against a push of \(local.nowPlaying), kept out: keeping the prior baseline for \(ack.episodeUrl, privacy: .public)")
                continue
            }
            store.recordAgreement(episodeUrl: ack.episodeUrl, version: ack.version, completed: completed)
        }

        for conflict in response.conflicts {
            guard let local = pushed[conflict.episodeUrl] else {
                logger.error("Conflict for un-pushed episodeUrl, no local side to resolve against: \(conflict.episodeUrl, privacy: .public)")
                continue
            }

            let resolution = PlaybackReconciler.resolve(
                local: local,
                baseline: store.baseline(for: conflict.episodeUrl),
                server: conflict.server.asPlaybackConflict,
                strategy: strategy
            )

            switch resolution {
            case let .adoptServer(position, completed, version):
                // Do NOT record the agreement here. Taking the server's value wholesale
                // IS an agreement at that version — but only once it actually lands, and
                // this function cannot see whether it will: `PlayerManager.applyPlaybackAdopt`
                // has its own `currentItem` guard (the episode can change mid-flight) that
                // can still discard this `Adopt`. Recording here would claim an agreement
                // for a value provably never taken. `version` travels WITH the `Adopt` so
                // the caller can record it itself, after that guard passes.
                outcome.adopts.append(Adopt(episodeUrl: conflict.episodeUrl, position: position, completed: completed, version: version))

            case let .rePushLocal(position, completed, baseVersion):
                guard attempt < maxAttempts else {
                    // Giving up is not agreeing: the baseline stays where it was, the row
                    // stays dirty, and the next cycle tries again from a clean attempt count.
                    logger.info("Playback CAS gave up after \(maxAttempts) attempts, leaving dirty: \(conflict.episodeUrl, privacy: .public)")
                    continue
                }
                outcome.rePushes.append(RePush(
                    episodeUrl: conflict.episodeUrl,
                    position: position,
                    completed: completed,
                    baseVersion: baseVersion
                ))

            case .keepLocalSilently:
                // Ladder (c) — both playing. Advance nothing, push nothing, say nothing.
                logger.debug("Both devices playing, each keeps its own position: \(conflict.episodeUrl, privacy: .public)")

            case let .prompt(localPosition, serverPosition):
                outcome.prompts.append(Prompt(
                    episodeUrl: conflict.episodeUrl,
                    localPosition: localPosition,
                    serverPosition: serverPosition
                ))
            }
        }

        if !response.accepted.isEmpty || !response.conflicts.isEmpty {
            store.persist()
        }

        return outcome
    }
}
