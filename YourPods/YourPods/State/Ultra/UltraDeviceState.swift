import Foundation
import os

/// Everything Ultra keeps on this device for one account, in one place, and the two things that
/// use it: sign-out of the Ultra-only account when its profile is deleted, and a purge.
///
/// **Device state only.** The server is never asked: this is what the phone itself forgets. Left alone, on purpose: the showcase list
/// (free examples every YourPods account sees, not the account's history), `UltraOfferModel`'s per-account memory (it is about the
/// offer), Ultra's settings, and saved lists and translations of Ultra text (only a purge touches those, through
/// `dropLocalUltraCopies`).
///
/// **Outboxes are dropped, never drained.** A done mark or a rating owed by an account that is leaving must not be sent after it goes.
/// The one exception is the unfollows `retire` keeps (see `clear(account:keepingOwedUnfollows:)`): they only end follows, and drain
/// only when that account is the Ultra account again. They last up to 30 days (`UltraUnfollowOutbox.maxAge`): a list is pruned when
/// it is loaded, and every account's list is swept once per process (`UltraUnfollowOutbox.sweepExpired`, from the after-sync pass).
///
/// `retire` can sign an account out, so it is reached from two places only, both when the profile removed is the one the Ultra-only
/// mode is in effect for (`accountToRetire`): `ProfileSelectionView.removeProfiles`, and onboarding's undo of the profile setup made
/// (`OnboardingSetupUndo.removeProfile`). With the mode absent nothing here changes anything.
@MainActor final class UltraDeviceState {

    /// What the routine reaches. Every part is the app's own object or a closure over it, so a test names fakes and the app names
    /// the real ones (`YourPodsApp.init`).
    struct Parts {
        var accounts: UltraAccountResolver
        var store: UltraStore
        /// The done-mark outbox, read at each use: the player manager holds it.
        var playedOutbox: @MainActor () -> UltraPlayedOutbox?
        var voteBook: UltraVoteBook
        var unfollowOutbox: UltraUnfollowOutbox
        /// `UltraRunPlayer.stop()`: a run that is playing ends, and never marks its clip done.
        var stopRun: @MainActor () -> Void
        /// `PlayerManager.dropClipRowsLocally()`: the clip rows leave Up Next, locally only.
        var dropClipRows: @MainActor () -> Void
        /// `TranscriptService.removeCachedUltraTranscripts()` and `ChapterService.clearCache()`.
        var dropCachedFiles: @MainActor () async -> Void
        /// After a purge only: this device's own copies of Ultra moments and topics in lists that sync with no account, and of
        /// Ultra text in translations bound to no profile. Synced copies are left to the server's re-read.
        var dropLocalUltraCopies: @MainActor (_ purgedAt: Date) async -> Void = { _ in }
    }

    private static let logger = Logger(subsystem: "com.yourpods", category: "ultra")

    private let parts: Parts

    init(parts: Parts) {
        self.parts = parts
    }

    // MARK: - Clearing

    /// Everything Ultra keeps on this device for `account` (its email, lowercased): the account's done marks, votes and unfollows are
    /// dropped unsent, its seen record is forgotten (and the store asks again whether it may be on, when it is on for this account),
    /// and the cached Ultra transcripts and chapters go. Those removals are keyed by `account`, not by the store's active account,
    /// which may already be another or none. The run and Up Next's clip rows are device-wide: they are the store's account's, so they
    /// are stopped (the run before its rows go) and dropped only while the store is on `account`; a clear for another account leaves
    /// them alone. Idempotent.
    /// - Parameter keepingOwedUnfollows: leaves the unfollow outbox as it is. `retire` passes true: an owed unfollow ends a follow that
    ///   is still running on the server, the outbox is keyed per account, and it drains only while that account is the Ultra account
    ///   again, so keeping it sends nothing for anyone else. A purge clears everything, the unfollows included.
    func clear(account: String, keepingOwedUnfollows: Bool = false) async {
        await clear(account: account, keepingOwedUnfollows: keepingOwedUnfollows,
                    ownsTheRun: EntitlementStore.isSameAccount(parts.store.account, as: account))
    }

    /// `clear(account:keepingOwedUnfollows:)`, with whether the run and the clip rows are `account`'s decided by the caller: `retire`
    /// reads it before it clears the mode, which moves the store off the account.
    private func clear(account: String, keepingOwedUnfollows: Bool, ownsTheRun: Bool) async {
        if ownsTheRun {
            parts.stopRun()
            parts.dropClipRows()
        } else {
            Self.logger.notice("⟦ULTRA⟧ clear for an account the store is not on: the run and the clip rows are left alone")
        }
        parts.playedOutbox()?.dropAll(account: account)
        parts.voteBook.dropAll(account: account)
        if !keepingOwedUnfollows { parts.unfollowOutbox.dropAll(account: account) }
        parts.store.forgetDeviceState(account: account)
        await parts.dropCachedFiles()
        Self.logger.notice("⟦ULTRA⟧ device state cleared for an account")
    }

    /// After an Ultra history purge at `purgedAt`: as `clear`, except that
    /// an unsent done mark, vote or unfollow stamped AFTER the purge is new activity and stays to be sent, and, when the store is on
    /// this account, this device's own copies of Ultra moments, topics and translated Ultra text go too (`dropLocalUltraCopies`).
    /// The store's re-evaluation reads the server again. The showcase list stays. Nothing of the listener's own library, positions,
    /// downloads, episode rows in Up Next or gPodder state is touched (`UltraPurgeLocalDataTests`).
    /// - Returns: whether the whole clear ran, which needs the store on `account`. At a sign-in the session is applied before the
    ///   store moves to the account, so only the part keyed by account runs; the purger then keeps no time, and the next session
    ///   answer clears in full.
    @discardableResult
    func clearAfterPurge(account: String, purgedAt: Date) async -> Bool {
        let ownsTheRun = EntitlementStore.isSameAccount(parts.store.account, as: account)
        if ownsTheRun {
            parts.stopRun()
            parts.dropClipRows()
        } else {
            Self.logger.notice("⟦ULTRA⟧ purge clear for an account the store is not on: the run, the clip rows and local copies are left alone")
        }
        parts.playedOutbox()?.dropMarks(account: account, stampedAtOrBefore: purgedAt)
        parts.voteBook.dropForPurge(account: account, purgedAt: purgedAt)
        parts.unfollowOutbox.dropEntries(account: account, stampedAtOrBefore: purgedAt)
        parts.store.forgetDeviceState(account: account)
        if ownsTheRun { await parts.dropLocalUltraCopies(purgedAt) }
        await parts.dropCachedFiles()
        Self.logger.notice("⟦ULTRA⟧ device state cleared after a purge")
        return ownsTheRun
    }

    // MARK: - Deleting the Ultra-only profile

    /// The email to retire when `removed` holds the profile the Ultra-only mode is in effect for, else nil. Only the mode in effect
    /// counts: with the mode absent (or stored but not in effect, because the YourPods profile is the active one), deleting a YourPods
    /// profile signs nothing out, as today. Which Firebase user is signed in is not asked: the question is which profile is removed.
    static func accountToRetire(removed: [ServerProfile], ultraOnly: UltraAccount?) -> String? {
        guard let ultraOnly, ultraOnly.binding == .ultraOnly, removed.contains(where: { $0.id == ultraOnly.profileID }) else {
            return nil
        }
        return ultraOnly.email
    }

    /// The profiles a removal of the active profile may promote to be the sync profile: `remaining`, without the Ultra-only profile
    /// while the mode is in effect. That profile is the Ultra account, never the sync profile: promoting it would start
    /// syncing the library to our server without the listener's choice. With the mode absent, or stored but not in effect, the list is
    /// unchanged.
    static func promotableProfiles(from remaining: [ServerProfile], ultraOnly: UltraAccount?) -> [ServerProfile] {
        guard let ultraOnly, ultraOnly.binding == .ultraOnly else { return remaining }
        return remaining.filter { $0.id != ultraOnly.profileID }
    }

    /// `promotableProfiles` for this device's resolver. Read BEFORE the profiles are removed, like `accountToRetire(removing:)`.
    func promotableProfiles(from remaining: [ServerProfile]) -> [ServerProfile] {
        Self.promotableProfiles(from: remaining, ultraOnly: parts.accounts.ultraOnlyAccount)
    }

    /// The account the Ultra-only mode is in effect for, read from this device's resolver at each call; nil with the mode absent or
    /// stored but not in effect. The profile list asks it before "Set Active" and marks the row it names.
    var currentUltraOnlyAccount: UltraAccount? { parts.accounts.ultraOnlyAccount }

    /// `accountToRetire` for this device's resolver. Read BEFORE the profiles are removed: with the profile gone the resolver reads
    /// the mode as absent.
    func accountToRetire(removing removed: [ServerProfile]) -> String? {
        Self.accountToRetire(removed: removed, ultraOnly: parts.accounts.ultraOnlyAccount)
    }

    /// Signs the account out, clears the mode, then clears the account's device state (but keeps the unfollows it still owes: see
    /// `clear(account:keepingOwedUnfollows:)`). `signOut` is the app's own pair, Firebase's sign-out and `SubscriptionManager.signOut()`
    /// (the Ultra account then hears of it through its hook), handed in by the caller so this file adds no Firebase sign-out site of
    /// its own.
    ///
    /// The sign-out is skipped in two cases. A different Firebase user is signed in: that session is not this account's, and signing
    /// it out would sign out someone else. Or a remaining saved YourPods profile on a server is this account
    /// (`EntitlementStore.savedProfileUsesSession`, the repo's rule "never sign out a session a saved profile syncs with"), read live
    /// from the resolver's saved profiles. Otherwise it runs: when the signed-in user is the account, and when nobody is signed in
    /// (harmless, and `SubscriptionManager.signOut()` then clears a lingering RevenueCat identity). The mode and the device state are
    /// cleared in every case. The profile is already removed when this runs, so the stored mode is cleared by value: the resolver reads it as
    /// absent by now, and `clearUltraOnly()` still re-applies the Sync Unlock gate. The signed-in email is read from the resolver's own
    /// dependency (`needsSignIn` reads the mode in effect, which is gone by now).
    func retire(account: String, signOut: @MainActor () async -> Void) async {
        Self.logger.notice("⟦ULTRA⟧ retiring the Ultra-only account: signing out, clearing the mode and the device state")
        // Read now: clearing the mode below moves the store off the account, and the run and clip rows are still this account's.
        let ownsTheRun = EntitlementStore.isSameAccount(parts.store.account, as: account)
        if let signedIn = parts.accounts.signedInEmail, !EntitlementStore.isSameAccount(signedIn, as: account) {
            Self.logger.notice("⟦ULTRA⟧ sign-out skipped: a different user is signed in, and that session is not this account's")
        } else if EntitlementStore.savedProfileUsesSession(of: account, in: parts.accounts.savedProfiles) {
            Self.logger.notice("⟦ULTRA⟧ sign-out skipped: a saved YourPods profile still syncs with this account's session")
        } else {
            await signOut()
        }
        parts.accounts.clearUltraOnly()
        forgetRememberedAdvisory(account: account)
        await clear(account: account, keepingOwedUnfollows: true, ownsTheRun: ownsTheRun)
    }

    /// Clears a stored mode that names one of `removed` when `accountToRetire` found no account to retire (the mode is stored but not in
    /// effect: a stale id, or the YourPods profile is the active one). Nothing is signed out and none of the account's Ultra state
    /// (`clear(account:)`) is cleared, as today. A mode that names another profile, or no mode at all, is left as it is.
    ///
    /// First, whatever the mode: the session answer remembered for a removed YourPods profile's account is forgotten
    /// (`forgetRememberedAdvisory(account:)`). This is the removal funnels' branch when nothing is retired, so a saved, inactive
    /// YourPods profile removed with the mode absent takes its remembered answer with it.
    func forgetMode(ifNaming removed: [ServerProfile]) {
        for account in removed.compactMap(UltraAccountResolver.liveYourPodsEmail(of:)) {
            forgetRememberedAdvisory(account: account)
        }
        guard let stored = parts.accounts.storedModeProfileID, removed.contains(where: { $0.id == stored }) else { return }
        Self.logger.notice("⟦ULTRA⟧ the stored Ultra-only mode names a removed profile that is not the Ultra account: clearing the mode")
        parts.accounts.clearUltraOnly()
    }

    /// Forgets `account`'s remembered session answer (`SettingsManager.lastUltraAdvisory`) once its profile is gone, unless a
    /// remaining saved YourPods profile on a server is still that account. Read after the removal, from the resolver's saved profiles.
    private func forgetRememberedAdvisory(account: String) {
        guard !EntitlementStore.savedProfileUsesSession(of: account, in: parts.accounts.savedProfiles) else {
            Self.logger.debug("⟦ULTRA⟧ remembered advisory kept: a saved YourPods profile is still this account")
            return
        }
        parts.store.forgetRememberedAdvisory(account: account)
    }
}
