import Foundation
import os

/// One done mark waiting to be posted: the clip (`ultra-moment:…` or `ultra-topic:…`) and when its end was reached.
/// Stored as JSON written by a default `JSONEncoder`, so `at` is the encoder's own number of seconds.
struct UltraPlayedMark: Codable, Equatable, Sendable {
    let clipId: String
    let at: Date
}

/// The done marks of Ultra moments and topics.
///
/// When a clip plays to its end the phone posts `POST /ultra/clips/played`. A mark is recorded first and posted second, so a
/// post that fails, or an app killed before it returns, loses nothing: the mark stays in `UserDefaults` under
/// `ultraPlayedOutbox_<account>` and is posted again by the next `drain`, which a YourPods Pro sync runs and no other
/// profile's sync does. The server keeps the earliest time and ignores a repeat, so a double post is harmless.
///
/// Only the account's own marks are ever read or posted; another account's stay where they are. With no account a mark is
/// dropped (there is nothing to key it by, and no client to send it through). At most 500 are kept, the oldest first to go.
///
/// **Replay waits for the Ultra flag.** Nothing Ultra sends unless the store is enabled, so `drain` posts only while
/// `isEnabled` is true and the marks wait otherwise. The store is disabled at cold launch until `/auth/session` answers, and a
/// background refresh may run before that: a replay from a launch or background sync is best-effort, and the marks go out at
/// the next sync after the flag is on, normally the next foreground one.
@MainActor final class UltraPlayedOutbox {

    /// The most marks kept for one account.
    static let cap = 500

    private static let logger = Logger(subsystem: "com.yourpods", category: "ultra")

    private let defaults: UserDefaults
    private let account: () -> String?
    private let now: () -> Date
    private let isEnabled: () -> Bool
    /// True while a `drain` runs. A second one returns at once: the running loop re-reads the queue after each post, so it
    /// also sends a mark recorded meanwhile, and two loops would only post the same first mark twice.
    private var draining = false

    /// - Parameters:
    ///   - account: the active account (`UltraStore.account`, lowercased), read at every use, so a profile switch re-points it.
    ///   - now: the clock `record` stamps a mark with.
    ///   - isEnabled: whether Ultra is on. `drain` sends nothing while it is false (the dark gate: nothing Ultra sends
    ///     unless the flag is on), and the marks wait for it. `record` does not look: a mark is a local fact. Required, with
    ///     no default, so no construction can leave the gate out (`UltraDarkGuardTests` scans for it).
    init(defaults: UserDefaults, account: @escaping () -> String?, now: @escaping () -> Date = Date.init,
         isEnabled: @escaping () -> Bool) {
        self.defaults = defaults
        self.account = account
        self.now = now
        self.isEnabled = isEnabled
    }

    /// The current account's marks, oldest first. Empty with no account or an unreadable stored value.
    var pending: [UltraPlayedMark] {
        guard let account = account() else { return [] }
        return load(account)
    }

    /// The account marks are filed under right now, as `record` would read it. A sync captures it at its start.
    var activeAccount: String? { account() }

    /// Keeps a mark for `clipId` with the current time. A clip that already has a mark keeps the earlier time and its place.
    /// - Parameter account: the account the clip was played under, which keys the mark; the active one when nil.
    func record(clipId: String, account explicit: String? = nil) {
        guard let account = explicit ?? account() else {
            Self.logger.notice("⟦ULTRA⟧ done mark dropped: no account clip=\(clipId, privacy: .public)")
            return
        }
        var marks = load(account)
        guard !marks.contains(where: { $0.clipId == clipId }) else {
            Self.logger.debug("⟦ULTRA⟧ done mark kept: already pending clip=\(clipId, privacy: .public)")
            return
        }
        marks.append(UltraPlayedMark(clipId: clipId, at: now()))
        if marks.count > Self.cap {
            let dropped = marks.count - Self.cap
            marks.removeFirst(dropped)
            Self.logger.notice("⟦ULTRA⟧ done marks over the cap: dropped \(dropped, privacy: .public) oldest")
        }
        save(marks, for: account)
        Self.logger.notice("⟦ULTRA⟧ done mark recorded clip=\(clipId, privacy: .public) pending=\(marks.count, privacy: .public)")
    }

    /// Posts the current account's marks in order. An entry leaves the queue on success or on a failure the server will give
    /// every time (`isTerminal`); the first failure of any other kind keeps it and the rest and stops. Nothing is posted
    /// without a client, while Ultra is off, or after the task is cancelled, and the loop ends if the account changes
    /// meanwhile: its marks must not go through another account's client.
    /// - Parameter boundTo: the account the caller's client belongs to; nothing is posted while another account is active.
    func drain(using api: (any UltraAPI)?, boundTo expected: String? = nil) async {
        guard let api else {
            Self.logger.debug("⟦ULTRA⟧ done marks wait: no YourPods client")
            return
        }
        guard isEnabled() else {
            Self.logger.debug("⟦ULTRA⟧ done marks wait: Ultra is off")
            return
        }
        guard !draining else {
            Self.logger.debug("⟦ULTRA⟧ done marks: a drain is already running")
            return
        }
        guard let started = account() else { return }
        if let expected, expected != started {
            Self.logger.notice("⟦ULTRA⟧ done marks wait: the active account is not the one this client belongs to")
            return
        }
        draining = true
        defer { draining = false }
        // At most `cap` posts per drain, so the loop ends whatever the queue does meanwhile. Each pass removes an entry or
        // returns, and a queue holds at most `cap`; marks recorded during the drain wait for the next one.
        for _ in 0..<Self.cap {
            guard !Task.isCancelled else {
                Self.logger.debug("⟦ULTRA⟧ done marks drain cancelled")
                return
            }
            guard isEnabled(), account() == started else {
                Self.logger.notice("⟦ULTRA⟧ done marks drain stopped: Ultra or the account changed")
                return
            }
            guard let mark = load(started).first else { return }
            do {
                try await api.clipPlayed(clipId: mark.clipId, at: mark.at)
                remove(mark.clipId, for: started)
                Self.logger.notice("⟦ULTRA⟧ done mark sent clip=\(mark.clipId, privacy: .public)")
            } catch {
                guard Self.isTerminal(error) else {
                    Self.logger.notice("⟦ULTRA⟧ done mark kept clip=\(mark.clipId, privacy: .public): \(error.localizedDescription)")
                    return
                }
                remove(mark.clipId, for: started)
                Self.logger.notice("⟦ULTRA⟧ done mark dropped clip=\(mark.clipId, privacy: .public): the server will not take it (\(error.localizedDescription))")
            }
        }
        Self.logger.notice("⟦ULTRA⟧ done marks drain stopped at its bound of \(Self.cap, privacy: .public) posts")
    }

    /// Records the mark under `account` (the account the clip was played under, captured when it started, not read now), then posts
    /// what is waiting (`drain`, bound to that account) in a task of its own. The one call a finished clip makes; the task is
    /// returned so a test can wait for it, and the caller does not have to.
    @discardableResult
    func recordAndSend(clipId: String, account: String, using api: (any UltraAPI)?) -> Task<Void, Never> {
        record(clipId: clipId, account: account)
        return Task { await drain(using: api, boundTo: account) }
    }

    /// Forgets every mark kept for `account`, unsent: its stored value and nothing else (the account is leaving this device, and a
    /// mark must not be posted after it goes). Another account's marks stay.
    func dropAll(account: String) {
        defaults.removeObject(forKey: key(account))
        Self.logger.notice("⟦ULTRA⟧ done marks dropped for an account")
    }

    /// After an Ultra history purge (the sync contract client duty 2): drops `account`'s unsent marks stamped at or before the purge
    /// (in whole seconds, as they go on the wire), which the server would drop; keeps later ones, which are sent as new activity.
    func dropMarks(account: String, stampedAtOrBefore purgedAt: Date) {
        let marks = load(account)
        let kept = marks.filter { !UltraPurgeClock.isAtOrBefore($0.at, purgedAt: purgedAt) }
        save(kept, for: account)
        Self.logger.notice("⟦ULTRA⟧ done marks after a purge: dropped \(marks.count - kept.count, privacy: .public), kept \(kept.count, privacy: .public)")
    }

    // MARK: Which failures drop an entry

    /// True when the server will give this answer every time, so keeping the entry would only repeat it at every sync.
    ///
    /// By status, whatever the body shape: a 4xx is terminal unless it is 401 (the session), 408 (a timeout) or 429 (a
    /// limit). `YourPodsProClient.ultraRequest` throws a refusal that carries a reason word as `UltraRefusal` with its status,
    /// and every other status through `validateResponse`, so each error that stands for a 4xx is mapped to its status here:
    /// `.httpError(status)`, `.forbidden` (403), `.conflict` and `.conflictStale` (409) and the Pro 402
    /// (`.subscriptionRequired`: Pro has lapsed, nothing the phone sends will land). A server older than topics support
    /// answers a topic's mark `400 moment_required`, and so does any server for an id it cannot read; that must not loop at every
    /// sync.
    ///
    /// Kept, with the drain stopping: `.accountLocked` (the "account pending" 403, a temporary lock), `.unauthorized`
    /// (401), `.rateLimited` (429), 5xx, no network, a cancelled request, and the Ultra 402. That 402 is account-level (the
    /// flag is off) and the drain runs only while Ultra is on: a store that meets it disables itself, the gate then holds the
    /// marks back, and the server drops its own when Ultra ends. An error type this does not know is kept as well.
    nonisolated static func isTerminal(_ error: any Error) -> Bool {
        if let refusal = error as? UltraRefusal { return isTerminalStatus(refusal.status) }
        guard let pro = error as? YourPodsProError else { return false }
        if pro.isSubscriptionRequired { return true }   // the Pro 402
        switch pro {
        case .httpError(let status): return isTerminalStatus(status)
        case .forbidden: return isTerminalStatus(403)
        case .conflict, .conflictStale: return isTerminalStatus(409)
        default: return false
        }
    }

    private nonisolated static func isTerminalStatus(_ status: Int) -> Bool {
        (400...499).contains(status) && ![401, 408, 429].contains(status)
    }

    // MARK: Storage

    private func key(_ account: String) -> String { "ultraPlayedOutbox_\(account)" }

    private func load(_ account: String) -> [UltraPlayedMark] {
        guard let data = defaults.data(forKey: key(account)) else { return [] }
        do {
            return try JSONDecoder().decode([UltraPlayedMark].self, from: data)
        } catch {
            Self.logger.error("⟦ULTRA⟧ done marks unreadable, treated as empty: \(error.localizedDescription)")
            return []
        }
    }

    private func save(_ marks: [UltraPlayedMark], for account: String) {
        if marks.isEmpty {
            defaults.removeObject(forKey: key(account))
            return
        }
        do {
            defaults.set(try JSONEncoder().encode(marks), forKey: key(account))
        } catch {
            Self.logger.error("⟦ULTRA⟧ done marks not saved: \(error.localizedDescription)")
        }
    }

    /// Removes the entry for `clipId` from what is stored NOW, not from a copy taken before the post: a mark recorded while
    /// the post was in flight must survive.
    private func remove(_ clipId: String, for account: String) {
        var marks = load(account)
        guard let index = marks.firstIndex(where: { $0.clipId == clipId }) else { return }
        marks.remove(at: index)
        save(marks, for: account)
    }
}
