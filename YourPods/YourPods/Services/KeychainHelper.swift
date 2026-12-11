import Foundation
import Security
import os

/// Non-secret presence only. A Keychain failure is never proof of absence.
enum FeedCredentialPresence: Sendable, Equatable {
    case present, absent, unknown
    init(status: OSStatus) {
        switch status {
        case errSecSuccess: self = .present
        case errSecItemNotFound: self = .absent
        default: self = .unknown
        }
    }
}

/// Protocol for Keychain operations, enabling mock injection in tests.
protocol KeychainStore {
    func save(password: String, forProfileId profileId: String) -> Bool
    func password(forProfileId profileId: String) -> String?
    func deletePassword(forProfileId profileId: String)
}

/// Secure storage for gPodder sync passwords using the iOS Keychain.
///
/// Uses `kSecAttrAccessibleAfterFirstUnlock` so passwords remain available during
/// background refresh and cold starts before unlock.
///
/// Service: `com.asecretcompany.yourpods.profile`
/// Account: profile ID
final class KeychainHelper: KeychainStore, Sendable {
    
    static let shared = KeychainHelper()
    
    private static let logger = Logger(subsystem: "com.yourpods", category: "keychain")
    private static let service = "com.asecretcompany.yourpods.profile"
    
    // MARK: - Save
    
    /// Store or update a password in the Keychain for the given profile.
    /// Returns `true` on success.
    @discardableResult
    func save(password: String, forProfileId profileId: String) -> Bool {
        guard let data = password.data(using: .utf8) else {
            Self.logger.warning("Failed to encode password as UTF-8 for profile \(profileId)")
            return false
        }
        
        // Try to update first (avoids delete + add race)
        let updateQuery: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: Self.service,
            kSecAttrAccount as String: profileId
        ]
        let updateAttributes: [String: Any] = [
            kSecValueData as String: data,
            kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlock
        ]
        
        let updateStatus = SecItemUpdate(updateQuery as CFDictionary, updateAttributes as CFDictionary)
        
        if updateStatus == errSecSuccess {
            Self.logger.debug("Updated Keychain password for profile \(profileId)")
            return true
        }
        
        if updateStatus == errSecItemNotFound {
            // Item doesn't exist yet — add it
            var addQuery = updateQuery
            addQuery[kSecValueData as String] = data
            addQuery[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlock
            
            let addStatus = SecItemAdd(addQuery as CFDictionary, nil)
            if addStatus == errSecSuccess {
                Self.logger.debug("Saved Keychain password for profile \(profileId)")
                return true
            } else {
                Self.logger.warning("Failed to add Keychain password for profile \(profileId): \(addStatus)")
                return false
            }
        }
        
        Self.logger.warning("Failed to update Keychain password for profile \(profileId): \(updateStatus)")
        return false
    }
    
    // MARK: - Read
    
    /// Retrieve the stored password for the given profile, or `nil` if not found.
    func password(forProfileId profileId: String) -> String? {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: Self.service,
            kSecAttrAccount as String: profileId,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne
        ]
        
        var result: AnyObject?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        
        guard status == errSecSuccess, let data = result as? Data else {
            if status != errSecItemNotFound {
                Self.logger.warning("Keychain read failed for profile \(profileId): \(status)")
            }
            return nil
        }
        
        return String(data: data, encoding: .utf8)
    }
    
    // MARK: - Delete
    
    /// Remove the stored password for the given profile.
    func deletePassword(forProfileId profileId: String) {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: Self.service,
            kSecAttrAccount as String: profileId
        ]
        
        let status = SecItemDelete(query as CFDictionary)
        if status != errSecSuccess && status != errSecItemNotFound {
            Self.logger.warning("Keychain delete failed for profile \(profileId): \(status)")
        }
    }
    
    // MARK: - Migration
    
    /// Migrate passwords from UserDefaults to Keychain for all saved profiles.
    /// Call once during app startup. Idempotent — skips if already migrated.
    static func migrateFromUserDefaultsIfNeeded(
        defaults: UserDefaults = .standard,
        defaultsReadable: Bool = true,
        save: (String, String) -> Bool = { KeychainHelper.shared.save(password: $0, forProfileId: $1) },
        existing: (String) -> String? = { KeychainHelper.shared.password(forProfileId: $0) }
    ) {
        let migrationKey = "keychainPasswordMigrationCompleted"
        
        guard !defaults.bool(forKey: migrationKey) else { return }
        // Before the first unlock the defaults read as empty: retry at the next launch, never stamp.
        guard defaultsReadable else {
            logger.info("Keychain password migration deferred: defaults unreadable")
            return
        }
        
        guard let data = defaults.data(forKey: "serverProfiles") else {
            // No profiles to migrate — mark as done
            defaults.set(true, forKey: migrationKey)
            return
        }
        // An entry this build cannot read is skipped; its password (if any) stays in defaults.
        let profiles = ServerProfile.decodeSavedList(data)
        
        var everythingMigrated = true
        for profile in profiles where !profile.isLocal {
            let udKey = "gpodder_password_\(profile.id)"
            if let password = defaults.string(forKey: udKey), !password.isEmpty {
                if let current = existing(profile.id), !current.isEmpty {
                    // A retry after a failed write: the user may have changed the password since, and the
                    // Keychain holds that one. The defaults copy is stale; drop it, never write it back.
                    defaults.removeObject(forKey: udKey)
                    logger.info("Keychain already holds a password for profile \(profile.id); dropped the defaults copy")
                } else if save(password, profile.id) {
                    defaults.removeObject(forKey: udKey)
                    logger.info("Migrated password to Keychain for profile \(profile.id)")
                } else {
                    // Leave in UserDefaults if Keychain write failed — don't lose the password, retry next launch
                    everythingMigrated = false
                    logger.warning("Keychain write failed for profile \(profile.id) — password kept in UserDefaults")
                }
            }
        }
        
        guard everythingMigrated else { return }
        defaults.set(true, forKey: migrationKey)
        logger.info("Keychain password migration completed")
    }
    
    // MARK: - Feed Credentials (per-podcast auth)
    
    /// Separate Keychain service for feed-level credentials (distinct from gPodder profile passwords).
    private static let feedService = "com.asecretcompany.yourpods.feed"
    
    /// JSON container for feed credentials.
    private struct FeedCreds: Codable {
        let u: String  // username
        let p: String  // password
    }
    
    /// Feed-state invalidation carries only the URL, never credential data.
    static let feedCredentialsDidChange = Notification.Name("YourPods.feedCredentialsDidChange")

    /// Check for an entry without requesting its secret payload. Run off the main actor.
    func feedCredentialPresence(forPodcastUrl podcastUrl: String) -> FeedCredentialPresence {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: Self.feedService,
            kSecAttrAccount as String: podcastUrl,
            kSecMatchLimit as String: kSecMatchLimitOne,
        ]
        return FeedCredentialPresence(status: SecItemCopyMatching(query as CFDictionary, nil))
    }

    struct FeedMutationSnapshot: Equatable {
        fileprivate let revision: UInt64
        fileprivate let active: Int
    }

    // Concurrency-safety: all access to the feed state is protected by `lock`. The lock is
    // held only for state bookkeeping or a synchronous local-value commit,
    // never for Keychain operations, notification delivery, or suspension.
    private final class FeedMutationState: @unchecked Sendable {
        private let lock = NSLock()
        private var feeds: [String: FeedMutationSnapshot] = [:]

        func begin(_ feed: String) {
            lock.lock(); defer { lock.unlock() }
            let state = feeds[feed] ?? FeedMutationSnapshot(revision: 0, active: 0)
            feeds[feed] = FeedMutationSnapshot(revision: state.revision &+ 1, active: state.active + 1)
        }

        func end(_ feed: String) {
            lock.lock(); defer { lock.unlock() }
            guard let state = feeds[feed] else { assertionFailure("end without begin for \(feed)"); return }
            feeds[feed] = FeedMutationSnapshot(revision: state.revision &+ 1, active: state.active - 1)
        }

        func snapshot(_ feed: String) -> FeedMutationSnapshot {
            lock.lock(); defer { lock.unlock() }
            return feeds[feed] ?? FeedMutationSnapshot(revision: 0, active: 0)
        }

        func commitIfUnchanged(_ feed: String, since snapshot: FeedMutationSnapshot, commit: () -> Void) -> Bool {
            lock.lock(); defer { lock.unlock() }
            let current = feeds[feed] ?? FeedMutationSnapshot(revision: 0, active: 0)
            guard snapshot.active == 0, current == snapshot else { return false }
            commit()
            return true
        }
    }

    private static let feedMutationState = FeedMutationState()

    static func feedMutationSnapshot(forPodcastUrl podcastUrl: String) -> FeedMutationSnapshot {
        feedMutationState.snapshot(podcastUrl)
    }

    static func commitIfFeedMutationUnchanged(
        forPodcastUrl podcastUrl: String, since snapshot: FeedMutationSnapshot, commit: () -> Void
    ) -> Bool {
        feedMutationState.commitIfUnchanged(podcastUrl, since: snapshot, commit: commit)
    }

    /// Coordinates a feed mutation and its notification; the hook allows a test to
    /// park notification delivery after the mutation has finished.
    static func withFeedCredentialMutation<T>(
        forPodcastUrl podcastUrl: String,
        beforeNotification: () -> Void = {},
        operation: () -> T
    ) -> T {
        feedMutationState.begin(podcastUrl)
        let result = operation()
        feedMutationState.end(podcastUrl)
        beforeNotification()
        NotificationCenter.default.post(name: feedCredentialsDidChange, object: podcastUrl)
        return result
    }

    /// Store feed credentials in the Keychain for a podcast URL.
    /// Returns `true` on success.
    @discardableResult
    func saveFeedCredentials(username: String, password: String, forPodcastUrl podcastUrl: String) -> Bool {
        return Self.withFeedCredentialMutation(forPodcastUrl: podcastUrl) {
            guard let data = try? JSONEncoder().encode(FeedCreds(u: username, p: password)) else {
                Self.logger.warning("Failed to encode feed credentials for \(podcastUrl)")
                return false
            }
        
            let updateQuery: [String: Any] = [
                kSecClass as String: kSecClassGenericPassword,
                kSecAttrService as String: Self.feedService,
                kSecAttrAccount as String: podcastUrl
            ]
            let updateAttributes: [String: Any] = [
                kSecValueData as String: data,
                kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlock
            ]
        
            let updateStatus = SecItemUpdate(updateQuery as CFDictionary, updateAttributes as CFDictionary)
        
            if updateStatus == errSecSuccess {
                Self.logger.debug("Updated feed credentials for \(podcastUrl)")
                return true
            }
        
            if updateStatus == errSecItemNotFound {
                var addQuery = updateQuery
                addQuery[kSecValueData as String] = data
                addQuery[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlock
            
                let addStatus = SecItemAdd(addQuery as CFDictionary, nil)
                if addStatus == errSecSuccess {
                    Self.logger.debug("Saved feed credentials for \(podcastUrl)")
                    return true
                } else {
                    Self.logger.warning("Failed to add feed credentials for \(podcastUrl): \(addStatus)")
                    return false
                }
            }
        
            Self.logger.warning("Failed to update feed credentials for \(podcastUrl): \(updateStatus)")
            return false
        }
    }
    
    /// A feed-credential read the Keychain refused with a status other than success or not-found: locked before first
    /// unlock, say. Transient, unlike an item that doesn't decode.
    struct FeedCredentialReadError: Error, Equatable {
        let status: OSStatus
    }

    /// Stored feed credentials for a podcast URL, telling "no login" (nil) from "couldn't read" (throws
    /// `FeedCredentialReadError`). Never logs the feed URL: it can carry a token.
    func readFeedCredentials(forPodcastUrl podcastUrl: String) throws -> (username: String, password: String)? {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: Self.feedService,
            kSecAttrAccount as String: podcastUrl,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne
        ]
        
        var result: AnyObject?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        return try Self.feedCredentials(fromReadStatus: status, data: result as? Data)
    }

    /// What one feed-credential read means. Only a status other than success or not-found throws (R12): that is
    /// transient, and the next read may succeed. A stored item that doesn't decode is persistent and the iPhone can't use
    /// it either, so it is no login (R13).
    static func feedCredentials(fromReadStatus status: OSStatus, data: Data?) throws
        -> (username: String, password: String)? {
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess else { throw FeedCredentialReadError(status: status) }
        guard let data, let creds = try? JSONDecoder().decode(FeedCreds.self, from: data) else {
            logger.warning("A stored feed credential doesn't decode; read as no login")
            return nil
        }
        return (creds.u, creds.p)
    }

    /// Retrieve stored feed credentials for a podcast URL. nil both when none are stored and when the read fails.
    func feedCredentials(forPodcastUrl podcastUrl: String) -> (username: String, password: String)? {
        do {
            return try readFeedCredentials(forPodcastUrl: podcastUrl)
        } catch {
            let status = (error as? FeedCredentialReadError)?.status ?? errSecSuccess
            Self.logger.warning("Feed credential read failed for \(podcastUrl): \(status)")
            return nil
        }
    }
    
    /// Remove stored feed credentials for a podcast URL.
    func deleteFeedCredentials(forPodcastUrl podcastUrl: String) {
        Self.withFeedCredentialMutation(forPodcastUrl: podcastUrl) {
            let query: [String: Any] = [
                kSecClass as String: kSecClassGenericPassword,
                kSecAttrService as String: Self.feedService,
                kSecAttrAccount as String: podcastUrl
            ]

            let status = SecItemDelete(query as CFDictionary)
            if status != errSecSuccess && status != errSecItemNotFound {
                Self.logger.warning("Feed credential delete failed for \(podcastUrl): \(status)")
            }
        }
    }
    
    /// Build a Basic auth header from stored feed credentials.
    /// Returns `"Basic <base64>"` or `nil` if no credentials stored.
    func buildBasicAuthHeader(forPodcastUrl podcastUrl: String) -> String? {
        guard let creds = feedCredentials(forPodcastUrl: podcastUrl) else { return nil }
        let combined = "\(creds.username):\(creds.password)"
        let encoded = Data(combined.utf8).base64EncodedString()
        return "Basic \(encoded)"
    }
    
    /// Resolves a playback header. The lookup parameter permits testing the worker boundary.
    @MainActor
    static func resolvePlaybackAuthHeader(
        forPodcastUrl podcastUrl: String,
        lookup: @escaping @Sendable (String) -> String? = { KeychainHelper.shared.buildBasicAuthHeader(forPodcastUrl: $0) }
    ) async -> String? {
        let worker = Task.detached(priority: .userInitiated) {
            guard !Task.isCancelled else { return nil as String? }
            return lookup(podcastUrl)
        }
        return await withTaskCancellationHandler {
            await worker.value
        } onCancel: {
            worker.cancel()
        }
    }

    // MARK: - Podcast Index API Credentials
    
    /// Separate Keychain service for Podcast Index API credentials.
    private static let podcastIndexService = "com.asecretcompany.yourpods.podcastindex"
    
    /// Store a Podcast Index credential (key or secret) in the Keychain.
    /// - Parameters:
    ///   - value: The credential value
    ///   - account: The account identifier ("apiKey" or "apiSecret")
    /// - Returns: `true` on success.
    @discardableResult
    func savePodcastIndexCredential(_ value: String, forAccount account: String) -> Bool {
        guard let data = value.data(using: .utf8) else {
            Self.logger.warning("Failed to encode Podcast Index credential for \(account)")
            return false
        }
        
        let updateQuery: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: Self.podcastIndexService,
            kSecAttrAccount as String: account
        ]
        let updateAttributes: [String: Any] = [
            kSecValueData as String: data,
            kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlock
        ]
        
        let updateStatus = SecItemUpdate(updateQuery as CFDictionary, updateAttributes as CFDictionary)
        
        if updateStatus == errSecSuccess {
            Self.logger.debug("Updated Podcast Index credential for \(account)")
            return true
        }
        
        if updateStatus == errSecItemNotFound {
            var addQuery = updateQuery
            addQuery[kSecValueData as String] = data
            addQuery[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlock
            
            let addStatus = SecItemAdd(addQuery as CFDictionary, nil)
            if addStatus == errSecSuccess {
                Self.logger.debug("Saved Podcast Index credential for \(account)")
                return true
            } else {
                Self.logger.warning("Failed to add Podcast Index credential for \(account): \(addStatus)")
                return false
            }
        }
        
        Self.logger.warning("Failed to update Podcast Index credential for \(account): \(updateStatus)")
        return false
    }
    
    /// Retrieve a Podcast Index credential from the Keychain.
    func podcastIndexCredential(forAccount account: String) -> String? {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: Self.podcastIndexService,
            kSecAttrAccount as String: account,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne
        ]
        
        var result: AnyObject?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        
        guard status == errSecSuccess, let data = result as? Data else {
            if status != errSecItemNotFound {
                Self.logger.warning("Podcast Index credential read failed for \(account): \(status)")
            }
            return nil
        }
        
        return String(data: data, encoding: .utf8)
    }
    
    /// Remove a Podcast Index credential from the Keychain.
    func deletePodcastIndexCredential(forAccount account: String) {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: Self.podcastIndexService,
            kSecAttrAccount as String: account
        ]
        
        let status = SecItemDelete(query as CFDictionary)
        if status != errSecSuccess && status != errSecItemNotFound {
            Self.logger.warning("Podcast Index credential delete failed for \(account): \(status)")
        }
    }
    
    // MARK: - Podcast Index Migration
    
    /// Migrate Podcast Index API credentials from UserDefaults to Keychain.
    /// Call once during app startup. Idempotent — skips if already migrated.
    static func migratePodcastIndexCredsFromUserDefaultsIfNeeded(
        defaults: UserDefaults = .standard,
        defaultsReadable: Bool = true,
        save: (String, String) -> Bool = { KeychainHelper.shared.savePodcastIndexCredential($0, forAccount: $1) },
        existing: (String) -> String? = { KeychainHelper.shared.podcastIndexCredential(forAccount: $0) }
    ) {
        let migrationKey = "keychainPodcastIndexMigrationCompleted"
        
        guard !defaults.bool(forKey: migrationKey) else { return }
        guard defaultsReadable else {
            logger.info("Podcast Index credential migration deferred: defaults unreadable")
            return
        }
        var everythingMigrated = true
        
        if let apiKey = defaults.string(forKey: "podcastIndexApiKey"), !apiKey.isEmpty {
            if let current = existing("apiKey"), !current.isEmpty {
                defaults.removeObject(forKey: "podcastIndexApiKey")
                logger.info("Keychain already holds the Podcast Index API key; dropped the defaults copy")
            } else if save(apiKey, "apiKey") {
                defaults.removeObject(forKey: "podcastIndexApiKey")
                logger.info("Migrated Podcast Index API key to Keychain")
            } else {
                everythingMigrated = false
                logger.warning("Keychain write failed for Podcast Index API key — kept in UserDefaults")
            }
        }
        
        if let apiSecret = defaults.string(forKey: "podcastIndexApiSecret"), !apiSecret.isEmpty {
            if let current = existing("apiSecret"), !current.isEmpty {
                defaults.removeObject(forKey: "podcastIndexApiSecret")
                logger.info("Keychain already holds the Podcast Index API secret; dropped the defaults copy")
            } else if save(apiSecret, "apiSecret") {
                defaults.removeObject(forKey: "podcastIndexApiSecret")
                logger.info("Migrated Podcast Index API secret to Keychain")
            } else {
                everythingMigrated = false
                logger.warning("Keychain write failed for Podcast Index API secret — kept in UserDefaults")
            }
        }
        
        guard everythingMigrated else { return }
        defaults.set(true, forKey: migrationKey)
        logger.info("Podcast Index credential migration completed")
    }
}

