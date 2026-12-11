import Foundation
import os

/// The step that sends Ultra's owed done marks and ratings after a sync, for an Ultra-only account, and
/// then ends the follows whose podcasts left this device's library (`UltraUnfollowOutbox`), which no orchestrator does either.
///
/// Under a YourPods profile `ProSyncOrchestrator` drains both outboxes through the profile's own client. With the YourPods profile
/// saved and inactive (Ultra-only mode) no orchestrator does, so `PodcastManager.refreshAndSyncReportingOutcome` calls this as the
/// last step of its pipeline, after the orchestrator, the auto-hide sweep, the prune, alert delivery and the sync's own outcome. It belongs to that one entry point and to no orchestrator: no orchestrator file names it,
/// so a Vault, Nextcloud or gPodder sync runs exactly the steps it ran before.
///
/// It drains nothing unless the mode is in effect (`UltraAccountResolver.ultraOnlyAccount`): never with the mode absent, and never
/// under a YourPods profile, where the account's binding is the sync profile and the orchestrator drains. The one thing it does
/// whatever the mode is the sweep of expired unfollow lists (below), because a listener who never comes back has no mode. It throws nothing and
/// touches neither `PodcastManager.lastSyncError` nor the cycle's server-half flag: a drain that fails leaves its entries in the
/// outbox for the next sync, and the sync that ran it is as complete as it was. At its budget (ten seconds) a run cancels its drains
/// and returns without waiting for them, so the sync is never held past the budget. A drain stuck behind a Firebase token refresh
/// (`getIDToken` cannot be cancelled) unwinds on its own after the run has returned: it is a cancelled task, so when the token comes
/// back `YourPodsProClient` ends its request as cancelled without sending it, and it starts nothing more. A request already on the
/// wire at the budget is cancelled by URLSession and the server may or may not have received it; that is accepted, because the entry
/// stays owed and the routes the drains write are idempotent. While such a drain unwinds, each outbox's own in-flight guard turns a
/// later pass's drain away.
///
/// The drains go through the resolver's facade (`ultraAPI()`, `voteAPI()`), never the wired sync client, and are bound to the
/// account the pass started for. An outbox sends nothing once its own active account is not that one (`boundTo:`), and the pass
/// itself stops before a drain once the Ultra account is not that one, so a mode that changes between the two drains cannot send
/// one account's entries through another's client, whichever of the outboxes and the resolver moves first. The Ultra-only client's
/// own 429 pause (`UltraAccountResolver.backoff`, never `PodcastManager.syncBackoff`) holds the pass back, before it starts and
/// between the drains.
@MainActor final class UltraAfterSyncPass {

    private static let logger = Logger(subsystem: "com.yourpods", category: "ultra")

    private let accounts: UltraAccountResolver
    private let playedOutbox: @MainActor () -> UltraPlayedOutbox?
    private let voteOutbox: @MainActor () -> UltraVoteOutbox?
    private let unfollowOutbox: @MainActor () -> UltraUnfollowOutbox?
    private let follows: @MainActor () -> [UltraFollow]?
    private let libraryKeys: @MainActor () -> Set<String>?
    private let budget: Duration
    private let sleep: @Sendable (Duration) async throws -> Void
    /// Whether this pass has swept the expired unfollow lists: it does so on its first run and never again. The app builds one pass,
    /// so that is once per process.
    private var sweptExpiredUnfollows = false

    /// Called after the unfollow drain when it left fewer entries than it found. The app points it at the Ultra scheduler's
    /// `kick()`, so the follows list is read again.
    var onUnfollowed: (@MainActor () -> Void)?

    /// - Parameters:
    ///   - accounts: who the Ultra account is, and the client that may be called on it.
    ///   - playedOutbox: the done-mark outbox, read at each run (the player manager holds it, and the app wires it after this is built).
    ///   - voteOutbox: the rating outbox, read at each run.
    ///   - unfollowOutbox: the unfollow outbox, read at each run. None by default.
    ///   - follows: the Ultra store's follows list once it has loaded, else nil (not known yet). Nil by default.
    ///   - libraryKeys: the feed keys of this device's library now, or nil when there is no active profile (the unfollows then wait).
    ///     Empty by default.
    ///   - budget: when a run stops. At the budget it starts nothing more, cancels the drains and the request on the wire, and returns
    ///     without waiting for them to unwind; what was not sent stays owed for the next sync.
    ///   - sleep: the budget's timer, `Task.sleep` in the app. A test passes its own, so no real time passes.
    init(accounts: UltraAccountResolver,
         playedOutbox: @escaping @MainActor () -> UltraPlayedOutbox?,
         voteOutbox: @escaping @MainActor () -> UltraVoteOutbox?,
         unfollowOutbox: @escaping @MainActor () -> UltraUnfollowOutbox? = { nil },
         follows: @escaping @MainActor () -> [UltraFollow]? = { nil },
         libraryKeys: @escaping @MainActor () -> Set<String>? = { [] },
         budget: Duration = .seconds(10),
         sleep: @escaping @Sendable (Duration) async throws -> Void = { try await Task.sleep(for: $0) }) {
        self.accounts = accounts
        self.playedOutbox = playedOutbox
        self.voteOutbox = voteOutbox
        self.unfollowOutbox = unfollowOutbox
        self.follows = follows
        self.libraryKeys = libraryKeys
        self.budget = budget
        self.sleep = sleep
    }

    /// Drains the done marks, then the votes, then the unfollows, through the Ultra-only client, within `budget`. Sends
    /// nothing, and starts no timer, unless the mode is in effect.
    ///
    /// Before it looks at the mode, the first run of a pass sweeps the unfollow lists kept on this device for entries owed longer than
    /// `UltraUnfollowOutbox.maxAge`: a list for an account that never becomes the Ultra account again
    /// is never loaded, so nothing else would drop it. The sweep is local and synchronous: no request, no task, outside the budget.
    /// It writes nothing when no unfollow list is stored. It runs here and not at launch, so an app host that never syncs never runs it.
    ///
    /// The drains run in a task of their own so the run can end without them. It returns when the drains end, when the budget timer
    /// fires, or when the caller is cancelled, whichever is first. At the budget and on the caller's cancellation it cancels the drains
    /// (which stops the request on the wire and every check before the next drain, as a cancelled sync does) and returns at once,
    /// without waiting for them to unwind: a Firebase token refresh in flight (`getIDToken`) is not cancellable, and the sync must not
    /// wait for it. The sync's outcome is already decided when this runs.
    func run() async {
        sweepExpiredUnfollowsOnce()
        guard let account = accounts.ultraOnlyAccount else {
            Self.logger.debug("⟦ULTRA⟧ after-sync pass skipped: the mode is not in effect")
            return
        }
        let email = account.email
        let ending = Ending()
        let drains = Task { @MainActor in
            await self.drain(account: email)
            ending.finish()
        }
        let budget = budget
        let sleep = sleep
        let timer = Task {
            do {
                try await sleep(budget)
            } catch {
                return   // the run ended first
            }
            guard !Task.isCancelled else { return }
            drains.cancel()
            if ending.finish() {
                Self.logger.notice("⟦ULTRA⟧ after-sync pass stopped at its budget: what was not sent waits for the next sync")
            }
        }
        await withTaskCancellationHandler {
            await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                ending.install(continuation)
            }
        } onCancel: {
            drains.cancel()
            ending.finish()
        }
        timer.cancel()
    }

    /// `UltraUnfollowOutbox.sweepExpired()`, on this pass's first run with an outbox to sweep. Not counted as done while the app has
    /// not wired the outbox yet, so a later run still does it.
    private func sweepExpiredUnfollowsOnce() {
        guard !sweptExpiredUnfollows, let unfollows = unfollowOutbox() else { return }
        sweptExpiredUnfollows = true
        unfollows.sweepExpired()
    }

    /// What ends a run: the drains finishing, the budget, or the caller's cancellation, whichever comes first. One continuation,
    /// resumed exactly once, whatever order the three arrive in (an already cancelled caller fires its cancellation before the
    /// continuation is installed), from any thread: the cancellation handler is synchronous and nonisolated, so a main-actor flag
    /// would make "returns at once" wait for the main actor.
    private final class Ending: Sendable {
        private enum State {
            case waiting
            case installed(CheckedContinuation<Void, Never>)
            case done
        }

        private let state = OSAllocatedUnfairLock(initialState: State.waiting)

        /// Hands over the continuation the run waits on; resumes it at once when the run was already ended.
        func install(_ continuation: CheckedContinuation<Void, Never>) {
            let resumeNow = state.withLock { state -> Bool in
                switch state {
                case .waiting:
                    state = .installed(continuation)
                    return false
                case .installed, .done:
                    return true
                }
            }
            if resumeNow { continuation.resume() }
        }

        /// Ends the run. True for the call that ended it, false for every later one.
        @discardableResult
        func finish() -> Bool {
            let (first, continuation) = state.withLock { state -> (Bool, CheckedContinuation<Void, Never>?) in
                switch state {
                case .waiting:
                    state = .done
                    return (true, nil)
                case .installed(let continuation):
                    state = .done
                    return (true, continuation)
                case .done:
                    return (false, nil)
                }
            }
            continuation?.resume()
            return first
        }
    }

    /// The three drains, for `email`, each behind `canContinue`.
    private func drain(account email: String) async {
        guard canContinue(before: "the done marks", account: email) else { return }
        await playedOutbox()?.drain(using: accounts.ultraAPI(), boundTo: email)
        guard canContinue(before: "the votes", account: email) else { return }
        await voteOutbox()?.drain(using: accounts.voteAPI(), boundTo: email)
        guard canContinue(before: "the unfollows", account: email) else { return }
        // No active profile: this device's library is not known, so a show subscribed again could not be told from one still gone.
        // The unfollows wait, unsent and undropped, for a sync with an active profile.
        guard let library = libraryKeys() else {
            Self.logger.debug("⟦ULTRA⟧ after-sync pass left the unfollows owed: there is no active profile")
            return
        }
        guard let unfollows = unfollowOutbox() else { return }
        let owed = unfollows.pending.count
        await unfollows.drain(using: accounts.ultraAPI(), boundTo: email, follows: follows(), libraryKeys: library)
        if unfollows.pending.count < owed { onUnfollowed?() }
    }

    /// False, with a line in the log, once the task is cancelled, the Ultra account is no longer `email` (the mode moved to another
    /// account, or went away), or the Ultra-only client's own 429 pause is running.
    private func canContinue(before drain: String, account email: String) -> Bool {
        guard !Task.isCancelled else {
            Self.logger.debug("⟦ULTRA⟧ after-sync pass stopped before \(drain, privacy: .public): the sync was cancelled")
            return false
        }
        guard accounts.ultraOnlyAccount?.email == email else {
            Self.logger.debug("⟦ULTRA⟧ after-sync pass stopped before \(drain, privacy: .public): the Ultra account is no longer the one it started for")
            return false
        }
        guard !accounts.backoff.isBlocked() else {
            Self.logger.debug("⟦ULTRA⟧ after-sync pass stopped before \(drain, privacy: .public): the Ultra client's 429 pause is running")
            return false
        }
        return true
    }
}
