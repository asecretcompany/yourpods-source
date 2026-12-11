import Foundation

/// What `PodcastManager.setSyncClient` asks before wiring a client. It is
/// `EntitlementStore` in the app and nil in unit tests, where nil means allow.
@MainActor
protocol SyncAdmission: AnyObject {
    /// Whether this client may be wired now.
    func admits(_ client: any SyncClient) -> Bool
    /// The server answered "account pending" on a sync route.
    func serverReportedAccountLocked()
}

/// Builds the sync client a saved profile needs: for the launch rewire, the resume after an unlock,
/// and the paused account's session check.
enum SyncClientFactory {
    /// The client for a sync profile, or nil for Vault or an incomplete profile.
    /// - Parameter authProvider: the YourPods auth provider to share with other users of it
    ///   (the launch rewire also gives it to `ShareLinkBuilder`). A new `FirebaseAuthProvider` when nil.
    static func makeClient(for profile: ServerProfile, authProvider: (any AuthProvider)? = nil) -> (any SyncClient)? {
        guard !profile.isLocal, let baseUrl = profile.baseUrl, let username = profile.username else { return nil }
        switch profile.profileType {
        case .yourpodsPro:
            return YourPodsProClient(baseUrl: baseUrl, authProvider: authProvider ?? FirebaseAuthProvider())
        case .gpodder:
            let password = KeychainHelper.shared.password(forProfileId: profile.id) ?? ""
            return GPodderClient(baseUrl: baseUrl, username: username, password: password, deviceId: profile.deviceId)
        case .gpodderNet:
            let password = KeychainHelper.shared.password(forProfileId: profile.id) ?? ""
            return GPodderClient(baseUrl: baseUrl, username: username, password: password,
                                 deviceId: profile.deviceId, flavor: .gpodderNet)
        }
    }
}

extension SyncClientFactory {
    /// The client for the YourPods account routes: Delete My Account, the GDPR export and Change Password.
    ///
    /// They need only the signed-in Firebase session, not a wired sync client, and the server serves them to a
    /// locked account (a locked account "still reaches /auth/* and /account/*"). A profile the
    /// Sync Unlock gate has paused has no wired client, so a wired one is used when there is one and a client for
    /// the check is built from the profile otherwise, never wired.
    /// - Returns: nil when neither exists (no YourPods profile).
    static func accountClient(wired: (any SyncClient)?, profile: ServerProfile?,
                              authProvider: (any AuthProvider)? = nil) -> YourPodsProClient? {
        if let client = wired as? YourPodsProClient { return client }
        guard let profile, profile.profileType == .yourpodsPro else { return nil }
        return makeClient(for: profile, authProvider: authProvider) as? YourPodsProClient
    }
}

extension ServerProfile {
    /// The saved profiles (`serverProfiles` in `UserDefaults.standard`), or none when unreadable.
    static func loadSaved(from defaults: UserDefaults = .standard) -> [ServerProfile] {
        guard let data = defaults.data(forKey: "serverProfiles") else { return [] }
        return decodeSavedList(data)
    }
}

/// The gate refused a sync client: sync is locked on this device.
enum SyncUnlockError: LocalizedError, Equatable {
    case locked

    var errorDescription: String? { SyncErrorCopy.syncLocked }
}
