import Foundation

/// The account a device's saved lists sync with, as their bases and create markers are keyed:
/// `"<server host, lowercased>/<Firebase UID>"`.
///
/// An email names neither a server nor one life of an account. Keyed by email, an account deleted on another
/// device and made again with the same email read every list this device had synced with it as deleted elsewhere, and purged
/// it; two YourPods profiles with one email on two servers purged each other's lists at every switch. An account made again
/// has a new Firebase UID, and the host tells the servers apart.
///
/// The UID is the device's one Firebase session, the one every Pro request's token is minted from, so the key names the
/// account the server answers as, whichever YourPods profile is active.
///
/// One server answers at three hostnames: `api.yourpods.app`, `share.yourpods.app` and `sync.yourpods.app` are one
/// container and one database on the server. So the three are one
/// host here, keyed `sync.yourpods.app`, and a profile moved from one name to another keeps its lists' bases. No list file
/// keyed by the other two names has shipped, so nothing is migrated.
enum SavedListAccountKey {
    /// The hostnames of the one YourPods server, lowercased, and the host they are keyed as.
    private static let yourPodsServerHosts: Set<String> = ["api.yourpods.app", "share.yourpods.app", "sync.yourpods.app"]
    private static let yourPodsServerKeyHost = "sync.yourpods.app"

    /// The key for `profile` signed in as `firebaseUID`. Nil unless `profile` is a YourPods profile with a server whose URL
    /// has a host, and `firebaseUID` is not empty. Only the host is lowercased: a Firebase UID is case-sensitive. The YourPods
    /// server's three hostnames key as one (`yourPodsServerHosts`); every other host is its own.
    static func current(profile: ServerProfile?, firebaseUID: String?) -> String? {
        guard let profile, profile.profileType == .yourpodsPro, !profile.isLocal,
              let baseUrl = profile.baseUrl, let host = URL(string: baseUrl)?.host(), !host.isEmpty,
              let firebaseUID, !firebaseUID.isEmpty else { return nil }
        let lowered = host.lowercased()
        let keyHost = yourPodsServerHosts.contains(lowered) ? yourPodsServerKeyHost : lowered
        return "\(keyHost)/\(firebaseUID)"
    }
}
