import Foundation

/// The saved sync profiles (`serverProfiles`), decoded once per stored value.
///
/// `UltraAccountResolver` reads the active and the saved profiles on every Ultra call while Ultra-only mode is set, and those
/// calls come from view rows. The list has many writers (onboarding, Manage Profiles, the setup connector, the Keychain
/// migration) and no single place that hears a change, so the memo is keyed by the stored bytes themselves: a read costs one
/// defaults lookup and a byte compare, and the list is decoded again only when the stored value differs from the one last
/// decoded. It cannot go stale.
@MainActor
final class SavedProfileListCache {
    private let defaults: UserDefaults
    private let decode: (Data) -> [ServerProfile]
    /// The stored value last decoded, and what it decoded to. Nothing stored reads as no profiles.
    private var memo: (data: Data?, profiles: [ServerProfile]) = (nil, [])

    init(defaults: UserDefaults, decode: @escaping (Data) -> [ServerProfile] = ServerProfile.decodeSavedList) {
        self.defaults = defaults
        self.decode = decode
    }

    /// The saved profiles, as `ServerProfile.loadSaved(from:)` reads them.
    var profiles: [ServerProfile] {
        let data = defaults.data(forKey: "serverProfiles")
        if data != memo.data { memo = (data, data.map(decode) ?? []) }
        return memo.profiles
    }
}
