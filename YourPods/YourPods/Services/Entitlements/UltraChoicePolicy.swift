import Foundation

/// The listener's answer on the Ultra choice screen.
enum UltraChoice: Equatable, Sendable { case keep, move }

/// What the Ultra choice screen offers.
struct UltraChoiceOffer: Equatable, Sendable {
    enum CurrentSync: Equatable, Sendable { case server(host: String), vault }
    enum Move: Equatable, Sendable {
        /// Vault is active and no YourPods profile is saved: today's `ConnectTarget.promote` (unchanged).
        case promoteVault(profileID: String)
        /// The adds-only upload into the YourPods profile, then the switch.
        case migrate
    }
    let email: String
    let currentSync: CurrentSync
    let move: Move
    /// False in the excluded same-server combination: only "Move" is offered.
    let keepAllowed: Bool
    /// "Keep" would leave the listener's own-server sync locked: show the warning and the purchase.
    let keepNeedsSyncUnlock: Bool
    /// Wording only: the YourPods profile was already saved and is not the one kept for Ultra only, so it was the sync once and "Move"
    /// reads "Switch back to YourPods sync". A listener who chose Keep never synced with YourPods: for them it reads "Move my library
    /// to YourPods".
    let moveIsSwitchBack: Bool
    let preselected: UltraChoice
    /// Leaving the screen without choosing sets "Keep". True only inside the setup flow, when `keepAllowed`, and when
    /// keeping needs no Sync Unlock warning: the mode is never set for a listener who has not confirmed with the warning on screen.
    let dismissalKeeps: Bool
}

/// What Settings shows for the Ultra account.
enum UltraAccountSettingsState: Equatable, Sendable {
    case hidden
    case ultraOnly(email: String, needsSignIn: Bool, currentSync: UltraChoiceOffer.CurrentSync)
    case canUseForUltraOnly(email: String, yourPodsIsActive: Bool)
}

/// The pure decisions behind the Ultra choice. Nothing here reads storage, StoreKit or the network. Main-actor isolated because
/// `UltraAccountResolver.isExcluded(active:ultra:)` and `SyncSetupConnector`'s constants are; every caller is UI or the coordinator.
@MainActor
enum UltraChoicePolicy {
    struct Input {
        var active: ServerProfile?
        var email: String
        /// The saved live YourPods profile of this account, when one is already saved.
        var savedProfile: ServerProfile?
        /// Whether the Ultra-only mode is in effect for `savedProfile`: the listener kept their sync and uses that account for Ultra
        /// only, so "Move" is not a switch back. The coordinator decides it by profile id (`ultraOnlyAccount?.profileID`), the setup
        /// connector by account (`EntitlementStore.ultraOnlyAccount()`): equivalent while one live YourPods account exists per device.
        var savedProfileIsUltraOnly: Bool
        /// `EntitlementStore.status(assumingUltraOnly: email)`.
        var statusAssumingUltraOnly: SyncAccessStatus
        var inSetupFlow: Bool
    }

    /// What the choice screen offers `input.email`'s account beside the active profile, or nil when there is no choice to make: no
    /// active profile (onboarding), or a YourPods profile on a server is the active one. The screen is only for a Nextcloud, gPodder,
    /// gpodder.net or Vault listener, and any YourPods profile on a server, blank username or not, ends
    /// `UltraAccountResolver`'s resolution: a mode set beside it would never be in effect.
    static func offer(_ input: Input) -> UltraChoiceOffer? {
        guard let active = input.active, !isYourPodsOnAServer(active) else { return nil }
        let isVault = active.isLocal
        // `isExcluded` reads only the server address, so with nothing saved yet the profile `connectAccount(.newProfile)` would
        // save stands in for it.
        let ultra = input.savedProfile ?? ServerProfile(name: input.email, baseUrl: SyncSetupConnector.yourPodsBaseURL,
                                                        username: input.email, deviceId: SyncSetupConnector.yourPodsDeviceID,
                                                        profileType: .yourpodsPro,
                                                        proProfileName: SyncSetupConnector.yourPodsDeviceID)
        let keepAllowed = !UltraAccountResolver.isExcluded(active: active, ultra: ultra)
        // Vault needs no Sync Unlock: only a gPodder or gpodder.net profile on a server can be left locked.
        let keepNeedsSyncUnlock = !isVault && (active.profileType == .gpodder || active.profileType == .gpodderNet)
            && input.statusAssumingUltraOnly == .locked
        return UltraChoiceOffer(
            email: input.email,
            currentSync: currentSync(of: active),
            move: isVault && input.savedProfile == nil ? .promoteVault(profileID: active.id) : .migrate,
            keepAllowed: keepAllowed,
            keepNeedsSyncUnlock: keepNeedsSyncUnlock,
            moveIsSwitchBack: input.savedProfile != nil && !input.savedProfileIsUltraOnly,
            preselected: !keepAllowed || isVault ? .move : .keep,
            dismissalKeeps: input.inSetupFlow && keepAllowed && !keepNeedsSyncUnlock)
    }

    /// What Settings shows for the Ultra account. The mode in effect is always shown, so the listener can leave it; otherwise the
    /// one saved live YourPods account is offered for Ultra only when its session says it has Ultra.
    /// - Parameter hasUltra: Whether the saved YourPods account's session says it has Ultra.
    static func settingsState(ultraOnly: UltraAccount?, needsSignIn: Bool, hasUltra: Bool, active: ServerProfile?,
                              saved: [ServerProfile]) -> UltraAccountSettingsState {
        if let ultraOnly {
            return .ultraOnly(email: ultraOnly.email, needsSignIn: needsSignIn, currentSync: active.map(currentSync(of:)) ?? .vault)
        }
        guard hasUltra else { return .hidden }
        let live = saved.compactMap { profile in UltraAccountResolver.liveYourPodsEmail(of: profile).map { (profile, $0) } }
        guard live.count == 1, let (profile, email) = live.first else { return .hidden }
        if profile.id == active?.id { return .canUseForUltraOnly(email: email, yourPodsIsActive: true) }
        // Another YourPods profile on a server (one with a blank username) is active: the resolver ends on it, so the mode could
        // never be in effect beside it.
        if let active, isYourPodsOnAServer(active) { return .hidden }
        guard !UltraAccountResolver.isExcluded(active: active, ultra: profile) else { return .hidden }
        return .canUseForUltraOnly(email: email, yourPodsIsActive: false)
    }

    enum Activation: Equatable, Sendable { case asToday, confirmMove }

    /// Activating the Ultra-only profile moves the library first, after the listener confirms; anything else activates as today.
    nonisolated static func activation(of profile: ServerProfile, ultraOnly: UltraAccount?) -> Activation {
        ultraOnly?.profileID == profile.id ? .confirmMove : .asToday
    }

    /// Whether an activation leaves the stored mode naming the active profile, which it may never do.
    nonisolated static func shouldClearStoredMode(activeProfileID: String?, storedModeProfileID: String?) -> Bool {
        guard let activeProfileID, let storedModeProfileID else { return false }
        return activeProfileID == storedModeProfileID
    }

    // MARK: - Private

    private static func currentSync(of active: ServerProfile) -> UltraChoiceOffer.CurrentSync {
        active.isLocal ? .vault : .server(host: UltraAccountResolver.host(of: active.baseUrl) ?? active.name)
    }

    /// The test `UltraAccountResolver.resolve()` ends on: a YourPods profile on a server, whatever its username.
    private static func isYourPodsOnAServer(_ profile: ServerProfile) -> Bool {
        profile.profileType == .yourpodsPro && !profile.isLocal
    }
}
