import Foundation
import os

/// A podcast that left this device's library while it may have had an Ultra follow: its feed key, its address as
/// the library held it, and when it left. Stored as JSON written by a default `JSONEncoder`.
struct UltraPendingUnfollow: Codable, Equatable, Sendable {
    let feedKey: String
    let feedUrl: String
    let removedAt: Date
}

/// Follows the server cannot see end (a client whose library lives elsewhere "MUST send the
/// DELETE itself when the podcast is removed").
///
/// In Ultra-only mode the library syncs to a gPodder or Nextcloud server, or stays on the device, so the YourPods server never learns
/// that a followed podcast left it. `PodcastManager.onSubscriptionsLeftLibrary` reports each removal event (an explicit unsubscribe,
/// or a completed subscription pull that removed the show), the app records it here under the Ultra-only account, and
/// `UltraAfterSyncPass` drains it after a sync. Never by comparing lists: an account on two devices, or with follows made on the web,
/// would lose follows this device never made.
///
/// **Privacy.** An unfollow is sent only for a feed the server's own follows list already names, and with the follow's own address,
/// so no library address leaves the device that the account had not already sent. A podcast that was never followed is dropped
/// unsent.
///
/// Kept per account in `UserDefaults` under `ultraUnfollowOutbox_<account>`, at most 500, the oldest first to go, and none for more
/// than 30 days (`maxAge`): when Ultra ends, the server ends every follow anyway. An entry kept for an account that
/// is not the Ultra account (`UltraDeviceState.retire` keeps them) expires the next time that account's list is loaded, which is when
/// that account is the Ultra account again. Sending waits for the Ultra flag, as the done-mark and vote outboxes do.
@MainActor final class UltraUnfollowOutbox {

    /// The most entries kept for one account.
    static let cap = 500

    /// How long an entry is kept: 30 days. An entry whose `removedAt` is more than this before `now()` is dropped unsent whenever
    /// its account's list is loaded.
    static let maxAge: TimeInterval = 30 * 24 * 60 * 60

    private static let logger = Logger(subsystem: "com.yourpods", category: "ultra")

    private let defaults: UserDefaults
    private let account: () -> String?
    private let now: () -> Date
    private let isEnabled: () -> Bool
    /// True while a `drain` runs. A second one returns at once.
    private var draining = false

    /// - Parameters:
    ///   - account: the active Ultra account (`UltraStore.account`, lowercased), read at every use.
    ///   - now: the clock `record` stamps a removal with, and every load measures an entry's age by.
    ///   - isEnabled: whether Ultra is on. `drain` sends nothing while it is false, and the entries wait for it. `record` does not
    ///     look: a removal is a local fact. Required, with no default, so no construction can leave the gate out
    ///     (`UltraDarkGuardTests` scans for it).
    init(defaults: UserDefaults, account: @escaping () -> String?, now: @escaping () -> Date = Date.init,
         isEnabled: @escaping () -> Bool) {
        self.defaults = defaults
        self.account = account
        self.now = now
        self.isEnabled = isEnabled
    }

    /// The current account's entries, oldest first, without any older than `maxAge` (dropped, and the drop stored). Empty with no
    /// account or an unreadable stored value.
    var pending: [UltraPendingUnfollow] {
        guard let account = account() else { return [] }
        return load(account)
    }

    /// A podcast left this device's library. Keyed by `UltraFeedKey.key(feedUrl)`; a URL with no key is dropped and logged. A feed
    /// that already has an entry keeps the earlier time and its place.
    /// - Parameter account: the Ultra account the removal belongs to; the active one when nil.
    func record(feedUrl: String, account explicit: String? = nil) {
        guard let account = explicit ?? account() else {
            Self.logger.notice("⟦ULTRA⟧ unfollow not recorded: no account")
            return
        }
        guard let key = UltraFeedKey.key(feedUrl) else {
            Self.logger.notice("⟦ULTRA⟧ unfollow not recorded: the address has no feed key")
            return
        }
        var entries = load(account)
        guard !entries.contains(where: { $0.feedKey == key }) else {
            Self.logger.debug("⟦ULTRA⟧ unfollow kept: already pending key=\(key, privacy: .private)")
            return
        }
        entries.append(UltraPendingUnfollow(feedKey: key, feedUrl: feedUrl, removedAt: now()))
        if entries.count > Self.cap {
            let dropped = entries.count - Self.cap
            entries.removeFirst(dropped)
            Self.logger.notice("⟦ULTRA⟧ unfollows over the cap: dropped \(dropped, privacy: .public) oldest")
        }
        save(entries, for: account)
        Self.logger.notice("⟦ULTRA⟧ unfollow recorded pending=\(entries.count, privacy: .public)")
    }

    /// Ends the follows the current account's entries name, oldest first. Per entry:
    /// 1. `libraryKeys` holds its key: subscribed again, so the entry is dropped and nothing is sent.
    /// 2. `follows` is nil: not known yet, so every entry is kept and the drain stops.
    /// 3. No follow has its key, or that follow was made after the removal (followed again since): dropped, nothing sent.
    /// 4. Otherwise `DELETE /ultra/follows` with the follow's own address; either `removed` answer settles the entry. A failure
    ///    `UltraPlayedOutbox.isTerminal` calls terminal drops it; any other keeps it and stops the drain.
    ///
    /// Nothing is sent without a client, while Ultra is off, after the task is cancelled, or while another account is active, and the
    /// loop ends if the account changes meanwhile.
    /// - Parameters:
    ///   - boundTo: the account the caller's client belongs to; nothing is sent while another account is active.
    ///   - follows: the server's list as the store holds it, or nil when it has not loaded since Ultra was enabled.
    ///   - libraryKeys: the feed keys in this device's library now.
    func drain(using api: (any UltraAPI)?, boundTo expected: String?, follows: [UltraFollow]?, libraryKeys: Set<String>) async {
        guard let api else {
            Self.logger.debug("⟦ULTRA⟧ unfollows wait: no Ultra client")
            return
        }
        guard isEnabled() else {
            Self.logger.debug("⟦ULTRA⟧ unfollows wait: Ultra is off")
            return
        }
        guard !draining else {
            Self.logger.debug("⟦ULTRA⟧ unfollows: a drain is already running")
            return
        }
        guard let started = account() else { return }
        if let expected, expected != started {
            Self.logger.notice("⟦ULTRA⟧ unfollows wait: the active account is not the one this client belongs to")
            return
        }
        draining = true
        defer { draining = false }
        // Each pass removes an entry or returns, and a queue holds at most `cap`, so the loop ends whatever the queue does meanwhile.
        for _ in 0..<Self.cap {
            guard !Task.isCancelled else {
                Self.logger.debug("⟦ULTRA⟧ unfollows drain cancelled")
                return
            }
            guard isEnabled(), account() == started else {
                Self.logger.notice("⟦ULTRA⟧ unfollows drain stopped: Ultra or the account changed")
                return
            }
            guard let entry = load(started).first else { return }
            if libraryKeys.contains(entry.feedKey) {
                remove(entry.feedKey, for: started)
                Self.logger.notice("⟦ULTRA⟧ unfollow dropped: the podcast is in the library again")
                continue
            }
            guard let follows else {
                Self.logger.debug("⟦ULTRA⟧ unfollows wait: the follows list has not loaded")
                return
            }
            guard let follow = follows.first(where: { UltraFeedKey.key($0.feedUrl) == entry.feedKey }) else {
                remove(entry.feedKey, for: started)
                Self.logger.notice("⟦ULTRA⟧ unfollow dropped unsent: the account does not follow it")
                continue
            }
            if let createdAt = follow.createdAt, createdAt > entry.removedAt {
                remove(entry.feedKey, for: started)
                Self.logger.notice("⟦ULTRA⟧ unfollow dropped unsent: followed again since it was removed")
                continue
            }
            do {
                let removed = try await api.unfollow(feedUrl: follow.feedUrl)
                remove(entry.feedKey, for: started)
                Self.logger.notice("⟦ULTRA⟧ unfollow sent removed=\(removed, privacy: .public)")
            } catch {
                guard UltraPlayedOutbox.isTerminal(error) else {
                    Self.logger.notice("⟦ULTRA⟧ unfollow kept: \(error.localizedDescription)")
                    return
                }
                remove(entry.feedKey, for: started)
                Self.logger.notice("⟦ULTRA⟧ unfollow dropped: the server will not take it (\(error.localizedDescription))")
            }
        }
        Self.logger.notice("⟦ULTRA⟧ unfollows drain stopped at its bound of \(Self.cap, privacy: .public)")
    }

    /// Applies the age limit to every account's stored list, not only the active one's. A list is pruned when it is loaded, and a list
    /// kept for an account that never becomes the Ultra account again (`UltraDeviceState.retire` keeps them) is never loaded, so this
    /// is what reaches it. Each list that lost entries is written back, and removed when it is empty; a list with nothing expired is
    /// not written, and with no list stored nothing is written at all. Local and synchronous: no request, no task. Logs one line, with
    /// counts only (never an account or an address).
    func sweepExpired() {
        let accounts = defaults.dictionaryRepresentation().keys
            .filter { $0.hasPrefix(Self.keyPrefix) }
            .map { String($0.dropFirst(Self.keyPrefix.count)) }
        var dropped = 0
        var lists = 0
        for account in accounts {
            let count = loadDroppingExpired(account).dropped
            if count > 0 {
                dropped += count
                lists += 1
            }
        }
        guard dropped > 0 else {
            Self.logger.debug("⟦ULTRA⟧ unfollow sweep: nothing owed for over \(Self.maxAgeDays, privacy: .public) days in \(accounts.count, privacy: .public) lists")
            return
        }
        Self.logger.notice("⟦ULTRA⟧ unfollow sweep: dropped \(dropped, privacy: .public) unsent from \(lists, privacy: .public) lists, owed for over \(Self.maxAgeDays, privacy: .public) days")
    }

    /// Forgets every entry kept for `account`.
    func dropAll(account: String) {
        defaults.removeObject(forKey: key(account))
        Self.logger.notice("⟦ULTRA⟧ unfollows dropped for an account")
    }

    /// After an Ultra history purge: the purge ended every follow it found, so an unfollow owed from before it
    /// has nothing left to end and goes. One recorded after it (a follow made since) stays.
    func dropEntries(account: String, stampedAtOrBefore purgedAt: Date) {
        let entries = load(account)
        let kept = entries.filter { !UltraPurgeClock.isAtOrBefore($0.removedAt, purgedAt: purgedAt) }
        if kept.isEmpty { defaults.removeObject(forKey: key(account)) } else { save(kept, for: account) }
        Self.logger.notice("⟦ULTRA⟧ unfollows after a purge: dropped \(entries.count - kept.count, privacy: .public), kept \(kept.count, privacy: .public)")
    }

    // MARK: Storage

    private static let keyPrefix = "ultraUnfollowOutbox_"

    private func key(_ account: String) -> String { Self.keyPrefix + account }

    /// `maxAge` in whole days, for the log.
    private static var maxAgeDays: Int { Int(maxAge / (24 * 60 * 60)) }

    /// `account`'s stored entries, without any that are more than `maxAge` old. A list that lost some is written back, with one log
    /// line, so an expired entry is neither read again nor logged again; a list that lost none is not written.
    private func load(_ account: String) -> [UltraPendingUnfollow] {
        let (kept, dropped) = loadDroppingExpired(account)
        if dropped > 0 {
            Self.logger.notice("⟦ULTRA⟧ unfollows expired: dropped \(dropped, privacy: .public) unsent, owed for over \(Self.maxAgeDays, privacy: .public) days")
        }
        return kept
    }

    /// The one place the age limit is applied, for `load` and `sweepExpired`: `account`'s stored entries without those more than
    /// `maxAge` old, and how many went. A list that lost some is written back (an empty one removes its key); a list that lost none,
    /// a missing one and an unreadable one are not written. Says nothing about a drop: its callers log it, once each.
    private func loadDroppingExpired(_ account: String) -> (kept: [UltraPendingUnfollow], dropped: Int) {
        guard let data = defaults.data(forKey: key(account)) else { return ([], 0) }
        let stored: [UltraPendingUnfollow]
        do {
            stored = try JSONDecoder().decode([UltraPendingUnfollow].self, from: data)
        } catch {
            Self.logger.error("⟦ULTRA⟧ unfollows unreadable, treated as empty: \(error.localizedDescription)")
            return ([], 0)
        }
        let current = now()
        let kept = stored.filter { current.timeIntervalSince($0.removedAt) <= Self.maxAge }
        let dropped = stored.count - kept.count
        if dropped > 0 { save(kept, for: account) }
        return (kept, dropped)
    }

    private func save(_ entries: [UltraPendingUnfollow], for account: String) {
        if entries.isEmpty {
            defaults.removeObject(forKey: key(account))
            return
        }
        do {
            defaults.set(try JSONEncoder().encode(entries), forKey: key(account))
        } catch {
            Self.logger.error("⟦ULTRA⟧ unfollows not saved: \(error.localizedDescription)")
        }
    }

    /// Removes the entry for `feedKey` from what is stored now, so an entry recorded while a DELETE was in flight survives.
    private func remove(_ feedKey: String, for account: String) {
        var entries = load(account)
        guard let index = entries.firstIndex(where: { $0.feedKey == feedKey }) else { return }
        entries.remove(at: index)
        save(entries, for: account)
    }
}
