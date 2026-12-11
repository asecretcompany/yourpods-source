import Foundation
import Observation
import os

/// What a purge came to.
enum UltraPurgeOutcome: Equatable {
    /// The server removed the history; this device cleared its own.
    case deleted
    /// The call failed (a `5xx`, no network, an unreadable answer): nothing was removed, and the listener may try again.
    case failed
    /// There is no Ultra account to purge.
    case noAccount
    /// Another purge is in flight.
    case busy
    /// The Ultra account changed while the call was out: nothing is applied or shown.
    case accountChanged
}

/// Deleting Ultra history.
///
/// `purge()` is the Settings control's call: `DELETE /account/ultra/history` for the Ultra account, then this device's own clear for
/// it (`clear`, wired to `UltraDeviceState.clearAfterPurge`), acted on the answer's `purgedAt`. `purgeTimeArrived` is every session
/// answer's `ultraPurgedAt` (client duty 1): a purge made on another device, or this one's echoed back.
///
/// The last purge time acted on is kept per account, as a time, in `UserDefaults` (`ultraPurgedAt_<account>`). A time is acted on when
/// none is stored, or when it is later than the stored one; the same time twice clears nothing. Acts run one at a time, in order.
@MainActor @Observable
final class UltraHistoryPurger {
    struct Dependencies {
        /// The Ultra account's client, nil without one.
        var api: @MainActor () -> (any UltraAccountAPI)?
        /// The Ultra account (lowercased email), nil without one.
        var account: @MainActor () -> String?
        /// Clears this device's Ultra state for the account after a purge at that time. Returns whether the whole clear ran
        /// (`UltraDeviceState.clearAfterPurge`).
        var clear: @MainActor (_ account: String, _ purgedAt: Date) async -> Bool
        var defaults: UserDefaults
        /// After a whole clear: what Pro syncs (lists holding moments, the queue, translations) still shows the purged moments until
        /// it is read again, so lists holding clips are marked for a re-read and one sync is started. Not awaited.
        var rereadSynced: @MainActor () -> Void
    }

    private static let logger = Logger(subsystem: "com.yourpods", category: "ultra")

    /// A purge call is out: the control's buttons are disabled.
    private(set) var isPurging = false
    @ObservationIgnored private let dependencies: Dependencies
    /// The act running now; the next one waits for it, so two acts never clear at once or store out of order.
    @ObservationIgnored private var running: Task<Void, Never>?

    init(dependencies: Dependencies) {
        self.dependencies = dependencies
    }

    static func storageKey(account: String) -> String { "ultraPurgedAt_\(account)" }

    /// The last purge time acted on for `account`, nil when none was.
    func storedPurgeTime(account: String) -> Date? {
        let key = Self.storageKey(account: account.lowercased())
        guard dependencies.defaults.object(forKey: key) != nil else { return nil }
        return Date(timeIntervalSinceReferenceDate: dependencies.defaults.double(forKey: key))
    }

    /// Sends the purge for the Ultra account. On success, clears this device's Ultra state for it (unless the account changed while the
    /// call was out). A failure clears and stores nothing: the server removed nothing, and the listener may try again.
    func purge() async -> UltraPurgeOutcome {
        guard !isPurging else { return .busy }
        guard let account = dependencies.account(), let api = dependencies.api() else {
            Self.logger.notice("⟦ULTRA⟧ purge: no Ultra account")
            return .noAccount
        }
        isPurging = true
        defer { isPurging = false }
        let answer: UltraHistoryPurgeAnswer
        do {
            answer = try await api.deleteUltraHistory()
        } catch {
            Self.logger.error("⟦ULTRA⟧ purge failed; nothing was removed: \(error.localizedDescription, privacy: .public)")
            return .failed
        }
        guard dependencies.account() == account else {
            Self.logger.notice("⟦ULTRA⟧ purge answered after the Ultra account changed; nothing applied here")
            return .accountChanged
        }
        Self.logger.notice("⟦ULTRA⟧ purge done; clearing this device's Ultra state")
        await act(on: answer.purgedAt, account: account)
        return .deleted
    }

    /// A session answer's `ultraPurgedAt` for `account` (the session's email). Nil, unreadable, the same time again or an earlier one
    /// clears nothing.
    func purgeTimeArrived(_ raw: String?, account: String?) async {
        guard let raw, let account, !account.isEmpty else { return }
        guard let purgedAt = UltraPurgeClock.parse(raw) else {
            Self.logger.error("⟦ULTRA⟧ session ultraPurgedAt unreadable; ignored")
            return
        }
        await act(on: purgedAt, account: account.lowercased())
    }

    /// Clears `account`'s Ultra state for a purge at `purgedAt` and stores the time, when the time is one to act on. Waits for any act
    /// already running, then decides against the time it stored.
    private func act(on purgedAt: Date, account: String) async {
        let previous = running
        let task = Task { @MainActor [weak self] in
            await previous?.value
            guard let self else { return }
            guard UltraPurgeClock.shouldAct(on: purgedAt, stored: self.storedPurgeTime(account: account)) else {
                Self.logger.debug("⟦ULTRA⟧ purge time already acted on; nothing cleared")
                return
            }
            Self.logger.notice("⟦ULTRA⟧ new purge time; clearing this device's Ultra state for the account")
            guard await self.dependencies.clear(account, purgedAt) else {
                Self.logger.notice("⟦ULTRA⟧ purge cleared only in part (the store is not on the account yet); its time is not kept")
                return
            }
            self.dependencies.defaults.set(purgedAt.timeIntervalSinceReferenceDate, forKey: Self.storageKey(account: account))
            self.dependencies.rereadSynced()
        }
        running = task
        await task.value
    }
}

/// The foreground re-check of the purge time (the sync contract client duty 1, as the web does it): on a return to the
/// foreground, for the signed-in YourPods account (Ultra or not), `POST /auth/session` at most once per `interval`, and only its
/// `ultraPurgedAt` is handed on (`deliver`, wired to `UltraHistoryPurger.purgeTimeArrived`). The answer is never applied as a
/// session: nothing else on the device is reset by it.
///
/// The window starts when the ask is made, even if it fails. A failure of any kind (no network, `429`, `5xx`, `401`) is no news,
/// with no retry inside the window. An answer that lands after the account changed, or that names another account, is dropped. No
/// account (Vault, gPodder) means no call.
@MainActor
final class UltraPurgeRecheck {
    struct Dependencies {
        /// The signed-in YourPods account (lowercased email), nil without one.
        var account: @MainActor () -> String?
        /// That account's `POST /auth/session` client, nil without one.
        var api: @MainActor () -> (any YourPodsAccountAPI)?
        /// Hands a session answer's `ultraPurgedAt` on, with the account it is for.
        var deliver: @MainActor (_ purgedAt: String?, _ account: String) async -> Void
        var now: @MainActor () -> Date
    }

    static let interval: TimeInterval = 10 * 60

    private static let logger = Logger(subsystem: "com.yourpods", category: "ultra")

    private let dependencies: Dependencies
    /// When the last ask was made, whatever came of it.
    private var lastAsked: Date?
    private var running: Task<Void, Never>?

    init(dependencies: Dependencies) {
        self.dependencies = dependencies
    }

    /// Asks the session when an ask is due, and returns the task that does it; nil when nothing is asked.
    @discardableResult
    func appBecameActive() -> Task<Void, Never>? {
        guard let account = dependencies.account(), !account.isEmpty else { return nil }
        let now = dependencies.now()
        if let lastAsked, now.timeIntervalSince(lastAsked) < Self.interval {
            Self.logger.debug("⟦ULTRA⟧ purge re-check: asked under 10 minutes ago; not asking")
            return nil
        }
        guard let api = dependencies.api() else {
            Self.logger.debug("⟦ULTRA⟧ purge re-check: no session client for the account; not asking")
            return nil
        }
        lastAsked = now
        let task = Task { @MainActor [weak self] in
            let answer: ProSessionResponse
            do {
                answer = try await api.validateSession()
            } catch {
                Self.logger.notice("⟦ULTRA⟧ purge re-check failed; no news until the next window: \(error.localizedDescription, privacy: .public)")
                return
            }
            guard let self, !Task.isCancelled else {
                Self.logger.notice("⟦ULTRA⟧ purge re-check cancelled; its answer is dropped")
                return
            }
            guard let current = self.dependencies.account(), EntitlementStore.isSameAccount(current, as: account),
                  EntitlementStore.isSameAccount(answer.user.email, as: account) else {
                Self.logger.notice("⟦ULTRA⟧ purge re-check answered after the account changed; nothing applied")
                return
            }
            await self.dependencies.deliver(answer.ultraPurgedAt, answer.user.email)
        }
        running = task
        return task
    }

    /// The app left the foreground: an ask in flight is cancelled, and its answer is never handed on.
    func appWentToBackground() {
        running?.cancel()
        running = nil
    }
}
