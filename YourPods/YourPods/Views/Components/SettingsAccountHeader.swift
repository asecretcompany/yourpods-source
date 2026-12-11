import Foundation

/// Pure-logic helper for the Settings Account section header.
/// Keeps the decision logic testable without SwiftUI dependencies.
enum SettingsAccountHeader {

    struct Resolved {
        let title: LocalizedStringResource
        let icon: String
        /// Whether the ULTRA badge sits beside the title: only "YourPods Pro" on a real sync profile, for an account with Ultra.
        let showsUltraBadge: Bool

        init(title: LocalizedStringResource, icon: String, showsUltraBadge: Bool = false) {
            self.title = title
            self.icon = icon
            self.showsUltraBadge = showsUltraBadge
        }
    }

    /// Determine the Account section header based on the active profile, Pro status and whether the account has Ultra.
    ///
    /// `isLocal` (a profile with no `baseUrl`) decides before the type does: `ServerProfile` defaults a Vault
    /// profile's `profileType` to `.gpodder`, so the type alone read "gPodder Sync" over a library that syncs nowhere.
    static func resolve(profileType: ProfileType?, isLocal: Bool, isPro: Bool, isUltra: Bool) -> Resolved {
        if isLocal {
            return Resolved(title: "Vault Mode", icon: "lock.shield")
        }
        switch profileType {
        case .yourpodsPro where isPro:
            return Resolved(title: "YourPods Pro", icon: "star.circle.fill", showsUltraBadge: isUltra)
        case .yourpodsPro:
            return Resolved(title: "YourPods Free Sync", icon: "arrow.triangle.2.circlepath.circle")
        case .gpodder, .gpodderNet:
            return Resolved(title: "gPodder Sync", icon: "server.rack")
        case nil:
            return Resolved(title: "Account", icon: "person.circle")
        }
    }

    /// Whether "Don't show this again" is offered: only once sync is unlocked (from any source) or
    /// with Pro. A listener with sync locked cannot hide the row. Who sees the row is `PlanRowPolicy.showsRow`: a dismissal
    /// recorded before 26.10 still hides it on the Mac, and on iOS once Ultra is hidden too.
    /// Force Push and Force Pull need a server. A Vault profile has none, and with no active profile the app runs as Vault,
    /// so both buttons are hidden there. `isLocal` decides: a Vault profile's type says `.gpodder`.
    static func showsForceSync(activeProfile: ServerProfile?) -> Bool {
        guard let activeProfile else { return false }
        return !activeProfile.isLocal
    }

    static func canHideProNudge(isPro: Bool, syncUnlocked: Bool) -> Bool {
        isPro || syncUnlocked
    }
}
