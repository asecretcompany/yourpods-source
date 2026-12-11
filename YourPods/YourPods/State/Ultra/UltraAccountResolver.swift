import Foundation
import os

/// How the Ultra account is bound to this device.
enum UltraAccountBinding: Equatable, Sendable {
    /// The active sync profile is the YourPods account: today's behaviour.
    case syncProfile
    /// A saved, inactive YourPods profile is used for Ultra only, while another profile (gPodder, Nextcloud, Vault) syncs.
    case ultraOnly
}

/// The account Ultra uses on this device.
struct UltraAccount: Equatable, Sendable {
    let profileID: String
    /// The profile's `username`, lowercased and nothing else: the string `SettingsManager.activeTierAccount` gives today,
    /// so `ultraSeen_<email>`, `ultraPlayedOutbox_<email>` and `ultraVotes_<email>` keep their keys.
    let email: String
    let binding: UltraAccountBinding
}

/// Who the Ultra account is, and what may be called on it.
///
/// The only place the Ultra-only account's client is built and handed out. It is handed out as `UltraAccountClient`, a facade
/// that is not a `SyncClient`, never as the Pro client, and it never reaches `setSyncClient` or the orchestrator factory: in
/// Ultra-only mode the app may send our server only the calls on the design's allow-list.
///
/// Not `@Observable`: callers re-read it on every call and hear of changes through `onChange`.
@MainActor
final class UltraAccountResolver {
    struct Dependencies {
        var activeProfile: @MainActor () -> ServerProfile?
        var savedProfiles: @MainActor () -> [ServerProfile]
        var ultraOnlyProfileID: @MainActor () -> String?
        var setUltraOnlyProfileID: @MainActor (String?) -> Void
        var wiredClient: @MainActor () -> (any SyncClient)?
        /// The signed-in Firebase user's email (`FirebaseAuthProvider().currentUserEmail`), nil when signed out.
        var signedInEmail: @MainActor () -> String?
        var isAccountLocked: @MainActor (String) -> Bool
        var makeClient: @MainActor (ServerProfile) -> YourPodsProClient?
    }

    enum Change: Sendable {
        /// The stored mode was set or cleared.
        case mode
        /// The Ultra-only account's state changed (locked, signed in or out).
        case accountState
    }

    /// Why `setUltraOnly(profileID:)` refused.
    enum ModeRefusal: Error, Equatable {
        case noSuchProfile
        case notAYourPodsAccount
        case profileIsActive
        /// The active gPodder profile is on the YourPods profile's server (an excluded combination).
        case activeSyncIsOnTheSameServer
    }

    private static let logger = Logger(subsystem: "com.yourpods", category: "ultra")

    private let dependencies: Dependencies

    /// The Ultra-only account's facade, kept for the profile id, server address and account it was built for (its lock hook
    /// reports that account).
    private var cached: (profileID: String, baseUrl: String, email: String, facade: UltraAccountClient)?

    /// The Ultra-only client's own 429 pause. Never `PodcastManager.syncBackoff`.
    let backoff = SyncBackoff()
    var onChange: (@MainActor (Change) -> Void)?
    /// Called from the Ultra-only client's account-lock hook with the account's email. The app points it at
    /// `EntitlementStore.recordAccountLocked(account:)`.
    var onAccountLocked: (@MainActor (String) -> Void)?

    init(dependencies: Dependencies) {
        self.dependencies = dependencies
    }

    // MARK: - Who the Ultra account is

    /// The active profile when it is a live YourPods profile (an active YourPods profile with a blank username is no account, and the
    /// stored mode is not read); otherwise the saved YourPods profile the stored mode names, when that combination is allowed;
    /// otherwise nil. The mode is never inferred.
    var account: UltraAccount? { resolve()?.account }

    /// `account` when its binding is `.ultraOnly`, else nil: "the mode is in effect".
    var ultraOnlyAccount: UltraAccount? {
        guard let account, account.binding == .ultraOnly else { return nil }
        return account
    }

    /// The profile id the stored mode names, whether or not the mode is in effect. Read-only: a profile removal clears a stale one.
    var storedModeProfileID: String? { dependencies.ultraOnlyProfileID() }

    /// The saved profiles, read now. Read-only: `UltraDeviceState.retire` keeps the session when one of them still syncs with it.
    var savedProfiles: [ServerProfile] { dependencies.savedProfiles() }

    /// The signed-in Firebase user's email, nil when nobody is signed in. Read-only: `UltraDeviceState.retire` signs out only when
    /// this user is the account being retired (or nobody is signed in).
    var signedInEmail: String? { dependencies.signedInEmail() }

    /// The account's email, the key Ultra's per-account stores use.
    var accountKey: String? { account?.email }

    /// The mode is in effect and the signed-in Firebase user is not that account: Ultra is dark until the listener signs in again.
    var needsSignIn: Bool {
        guard let account = ultraOnlyAccount else { return false }
        return !EntitlementStore.isSameAccount(dependencies.signedInEmail(), as: account.email)
    }

    // MARK: - What may be called on it

    /// The Ultra routes. Called from view rows, so with a wired YourPods client or the mode absent it reads no profile.
    func ultraAPI() -> (any UltraAPI)? {
        if let wired = dependencies.wiredClient() as? YourPodsProClient { return wired }
        guard dependencies.ultraOnlyProfileID() != nil else { return nil }
        return ultraOnlyFacade()
    }

    /// The ratings route, under the same rules as `ultraAPI()`.
    func voteAPI() -> (any UltraVoteAPI)? {
        if let wired = dependencies.wiredClient() as? YourPodsProClient { return wired }
        guard dependencies.ultraOnlyProfileID() != nil else { return nil }
        return ultraOnlyFacade()
    }

    /// `/auth/session` and `/account/ultra`. For the active YourPods profile, today's client: the wired one, or one built for the
    /// call while the Sync Unlock gate has paused it.
    ///
    /// For the Ultra-only account it ignores the lock, as `sessionAPI()` does: a pending account may buy Ultra too,
    /// which is why the paused YourPods profile above gets a client built for the call, and only a session answer clears the
    /// lock (a locked account behaves the same in both modes). It still needs the mode in effect and the
    /// signed-in Firebase user to be the account. `ultraAPI()` and `voteAPI()` keep refusing a locked account.
    func accountAPI() -> (any UltraAccountAPI & YourPodsAccountAPI)? {
        if dependencies.ultraOnlyProfileID() != nil, let resolved = resolve(), resolved.account.binding == .ultraOnly {
            return signedInFacade(for: resolved)
        }
        return SyncClientFactory.accountClient(wired: dependencies.wiredClient(), profile: dependencies.activeProfile())
    }

    /// `POST /auth/session` for the Ultra-only account: the launch session check. Like `accountAPI()` it reaches a locked account,
    /// because only a session answer clears the lock (as the paused YourPods profile's check-only client does;
    /// a locked account behaves the same in both modes). Nil without the mode in effect, or while the signed-in Firebase user is not
    /// the account. Typed as `YourPodsAccountAPI`, the narrowest protocol that carries `validateSession()`.
    func sessionAPI() -> (any YourPodsAccountAPI)? {
        guard dependencies.ultraOnlyProfileID() != nil, let resolved = resolve(), resolved.account.binding == .ultraOnly else {
            return nil
        }
        return signedInFacade(for: resolved)
    }

    // MARK: - The mode

    /// Whether Ultra-only mode is barred for `ultra` while `active` syncs: a gPodder profile on the YourPods profile's own host
    /// already keeps its library on our server. Decided by host alone, case-insensitively: the app cannot map a
    /// `/api/2` login to an account email.
    static func isExcluded(active: ServerProfile?, ultra: ServerProfile) -> Bool {
        guard let active, active.profileType == .gpodder || active.profileType == .gpodderNet,
              let activeHost = host(of: active.baseUrl), let ultraHost = host(of: ultra.baseUrl) else { return false }
        return activeHost == ultraHost
    }

    /// Uses the saved YourPods profile `profileID` for Ultra only. Writes nothing on a refusal.
    func setUltraOnly(profileID: String) throws(ModeRefusal) {
        guard let profile = dependencies.savedProfiles().first(where: { $0.id == profileID }) else {
            Self.logger.info("⟦ULTRA⟧ Ultra-only refused: no saved profile has that id")
            throw .noSuchProfile
        }
        guard Self.liveYourPodsEmail(of: profile) != nil else {
            Self.logger.info("⟦ULTRA⟧ Ultra-only refused: the profile is not a YourPods account on a server")
            throw .notAYourPodsAccount
        }
        let active = dependencies.activeProfile()
        guard active?.id != profile.id else {
            Self.logger.info("⟦ULTRA⟧ Ultra-only refused: the profile is the active sync profile")
            throw .profileIsActive
        }
        guard !Self.isExcluded(active: active, ultra: profile) else {
            Self.logger.info("⟦ULTRA⟧ Ultra-only refused: the active gPodder profile is on the same server")
            throw .activeSyncIsOnTheSameServer
        }
        dependencies.setUltraOnlyProfileID(profile.id)
        Self.logger.info("⟦ULTRA⟧ Ultra-only mode set")
        onChange?(.mode)
    }

    /// Clears the mode. Fires `onChange(.mode)` only if a value was stored.
    func clearUltraOnly() {
        cached = nil
        guard dependencies.ultraOnlyProfileID() != nil else {
            Self.logger.debug("⟦ULTRA⟧ Ultra-only clear skipped: the mode is absent")
            return
        }
        dependencies.setUltraOnlyProfileID(nil)
        Self.logger.info("⟦ULTRA⟧ Ultra-only mode cleared")
        onChange?(.mode)
    }

    /// The Ultra-only account's sign-in or lock state changed. Fires `onChange(.accountState)` only while the mode is in effect.
    func noteAccountStateChanged() {
        guard ultraOnlyAccount != nil else {
            Self.logger.debug("⟦ULTRA⟧ account state change ignored: the mode is not in effect")
            return
        }
        onChange?(.accountState)
    }

    // MARK: - Private

    /// The account and the profile it comes from, by the rules on `account`.
    private func resolve() -> (account: UltraAccount, profile: ServerProfile)? {
        let active = dependencies.activeProfile()
        // An active YourPods profile on a server ends resolution: its account, or none when its username is blank. It never falls
        // through to the Ultra-only rule, which is for a gPodder, Nextcloud or Vault profile beside a saved YourPods one: a key for
        // another account would sit beside this profile's own wired client.
        if let active, active.profileType == .yourpodsPro, !active.isLocal {
            guard let email = Self.liveYourPodsEmail(of: active) else {
                Self.logger.debug("⟦ULTRA⟧ the active YourPods profile has no username: no Ultra account")
                return nil
            }
            return (UltraAccount(profileID: active.id, email: email, binding: .syncProfile), active)
        }
        guard let id = dependencies.ultraOnlyProfileID() else { return nil }
        guard let profile = dependencies.savedProfiles().first(where: { $0.id == id }),
              let email = Self.liveYourPodsEmail(of: profile),
              profile.id != active?.id,
              !Self.isExcluded(active: active, ultra: profile) else {
            Self.logger.debug("⟦ULTRA⟧ the stored Ultra-only mode names no usable YourPods profile: reading it as absent")
            return nil
        }
        return (UltraAccount(profileID: profile.id, email: email, binding: .ultraOnly), profile)
    }

    /// The Ultra-only facade when the mode is in effect, else nil.
    private func ultraOnlyFacade() -> UltraAccountClient? {
        guard let resolved = resolve(), resolved.account.binding == .ultraOnly else { return nil }
        return usableFacade(for: resolved)
    }

    /// The facade, while the signed-in Firebase user is the account and the account is not locked.
    private func usableFacade(for resolved: (account: UltraAccount, profile: ServerProfile)) -> UltraAccountClient? {
        guard !dependencies.isAccountLocked(resolved.account.email) else {
            Self.logger.debug("⟦ULTRA⟧ no Ultra-only client: the account is locked")
            return nil
        }
        return signedInFacade(for: resolved)
    }

    /// The facade, while the signed-in Firebase user is the account, locked or not.
    private func signedInFacade(for resolved: (account: UltraAccount, profile: ServerProfile)) -> UltraAccountClient? {
        let email = resolved.account.email
        guard EntitlementStore.isSameAccount(dependencies.signedInEmail(), as: email) else {
            Self.logger.debug("⟦ULTRA⟧ no Ultra-only client: the Firebase session is not the Ultra account")
            return nil
        }
        return facade(for: resolved.profile, email: email)
    }

    /// One facade per profile id, server address and account, its hooks installed once when it is built.
    private func facade(for profile: ServerProfile, email: String) -> UltraAccountClient? {
        guard let baseUrl = profile.baseUrl else {
            Self.logger.error("⟦ULTRA⟧ no Ultra-only client: the YourPods profile has no server address")
            return nil
        }
        if let cached, cached.profileID == profile.id, cached.baseUrl == baseUrl, cached.email == email { return cached.facade }
        guard let client = dependencies.makeClient(profile) else {
            Self.logger.error("⟦ULTRA⟧ no Ultra-only client: the profile built no YourPods client")
            return nil
        }
        let facade = UltraAccountClient(client: client)
        let backoff = backoff
        facade.installHooks(
            onAccountLocked: { [weak self] in
                Task { @MainActor [weak self] in self?.accountLocked(email) }
            },
            onRateLimited: { seconds in backoff.note(retryAfterSec: seconds) })
        cached = (profile.id, baseUrl, email, facade)
        Self.logger.info("⟦ULTRA⟧ built the Ultra-only client")
        return facade
    }

    private func accountLocked(_ email: String) {
        Self.logger.info("⟦ULTRA⟧ the Ultra-only account answered account pending")
        onAccountLocked?(email)
        noteAccountStateChanged()
    }

    /// The lowercased username of a YourPods profile on a server, else nil. A blank username is no account, as
    /// `EntitlementStore.status` reads one, so the resolver and the gate never disagree about whether the mode is in effect.
    static func liveYourPodsEmail(of profile: ServerProfile) -> String? {
        guard profile.profileType == .yourpodsPro, !profile.isLocal, let username = profile.username,
              !username.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
        return username.lowercased()
    }

    /// The lowercased host of a stored server address, with or without its scheme.
    static func host(of baseUrl: String?) -> String? {
        guard let baseUrl else { return nil }
        let withScheme = baseUrl.contains("://") ? baseUrl : "https://" + baseUrl
        guard let host = URLComponents(string: withScheme)?.host, !host.isEmpty else { return nil }
        return host.lowercased()
    }
}
