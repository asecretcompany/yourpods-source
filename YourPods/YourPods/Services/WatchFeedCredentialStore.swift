// YourPods/YourPods/Services/WatchFeedCredentialStore.swift
import Foundation
import Security
import os

/// The Keychain half of the Watch's feed-login store. A protocol so `WatchFeedCredentialStore` can be tested
/// over memory, and so one test can run the real Keychain under a service of its own.
protocol WatchFeedCredentialKeychain: Sendable {
    /// Every account (feed URL) stored. Empty when the Keychain can't be read.
    func accounts() -> [String]
    /// The login stored for `account`, or nil when there is none.
    func read(account: String) -> WatchWireFormat.FeedCredential?
    /// Adds the login, or replaces the one stored for the same feed URL. Returns whether it was saved.
    @discardableResult func upsert(_ credential: WatchWireFormat.FeedCredential) -> Bool
    /// Removes the login stored for `account`. Removing one that isn't there is not an error.
    func delete(account: String)
}

/// One generic-password item per feed URL under `service`: account = the feed URL, value = `{"u":…,"p":…}`
/// (the shape `KeychainHelper` uses for the iPhone's feed logins), `kSecAttrAccessibleAfterFirstUnlock`.
struct SystemWatchFeedCredentialKeychain: WatchFeedCredentialKeychain {
    private static let logger = Logger(subsystem: "com.yourpods", category: "keychain")

    private struct Stored: Codable {
        let u: String  // username
        let p: String  // password
    }

    let service: String

    init(service: String) {
        self.service = service
    }

    private func baseQuery(account: String? = nil) -> [String: Any] {
        var query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
        ]
        if let account { query[kSecAttrAccount as String] = account }
        return query
    }

    func accounts() -> [String] {
        var query = baseQuery()
        query[kSecMatchLimit as String] = kSecMatchLimitAll
        query[kSecReturnAttributes as String] = true

        var result: AnyObject?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        guard status == errSecSuccess, let rows = result as? [[String: Any]] else {
            if status != errSecItemNotFound {
                Self.logger.warning("Watch feed login listing failed: \(status)")
            }
            return []
        }
        return rows.compactMap { $0[kSecAttrAccount as String] as? String }
    }

    func read(account: String) -> WatchWireFormat.FeedCredential? {
        var query = baseQuery(account: account)
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne

        var result: AnyObject?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        guard status == errSecSuccess,
              let data = result as? Data,
              let stored = try? JSONDecoder().decode(Stored.self, from: data) else {
            if status != errSecItemNotFound {
                Self.logger.warning("Watch feed login read failed: \(status)")
            }
            return nil
        }
        return WatchWireFormat.FeedCredential(feedUrl: account, username: stored.u, password: stored.p)
    }

    @discardableResult
    func upsert(_ credential: WatchWireFormat.FeedCredential) -> Bool {
        guard let data = try? JSONEncoder().encode(Stored(u: credential.username, p: credential.password)) else {
            Self.logger.warning("Could not encode a watch feed login")
            return false
        }

        // Update first, so a login is never absent between a delete and an add.
        let identity = baseQuery(account: credential.feedUrl)
        let attributes: [String: Any] = [
            kSecValueData as String: data,
            kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlock,
        ]
        let updateStatus = SecItemUpdate(identity as CFDictionary, attributes as CFDictionary)
        if updateStatus == errSecSuccess { return true }
        guard updateStatus == errSecItemNotFound else {
            Self.logger.warning("Watch feed login update failed: \(updateStatus)")
            return false
        }

        var addQuery = identity
        addQuery.merge(attributes) { _, new in new }
        let addStatus = SecItemAdd(addQuery as CFDictionary, nil)
        if addStatus != errSecSuccess {
            Self.logger.warning("Watch feed login add failed: \(addStatus)")
        }
        return addStatus == errSecSuccess
    }

    func delete(account: String) {
        let status = SecItemDelete(baseQuery(account: account) as CFDictionary)
        if status != errSecSuccess && status != errSecItemNotFound {
            Self.logger.warning("Watch feed login delete failed: \(status)")
        }
    }
}

/// The feed logins the iPhone copied to the Watch: one Keychain item per feed URL, replaced as a whole by each
/// newer set the iPhone sends. The last version applied is kept in `UserDefaults` (it is not secret); nothing
/// derived from a login ever is. Nothing here logs a feed URL, a username or a password: counts and versions only.
// Concurrency-safety: `lock` is held across every read and write of the Keychain and of the version in
// `defaults`, and `keychain` and `defaults` are never reassigned, so a caller never sees a half-applied set.
final class WatchFeedCredentialStore: @unchecked Sendable {
    /// The Watch's own Keychain service, apart from the iPhone's `com.asecretcompany.yourpods.feed`.
    static let keychainService = "com.asecretcompany.yourpods.watch.feed"
    /// The one `UserDefaults` key this store writes: the version of the last set applied.
    static let versionDefaultsKey = "watch_feed_credentials_version"
    static let shared = WatchFeedCredentialStore()

    private static let logger = Logger(subsystem: "com.yourpods", category: "watch")

    private let keychain: WatchFeedCredentialKeychain
    private let defaults: UserDefaults
    private let lock = NSLock()

    init(keychain: WatchFeedCredentialKeychain = SystemWatchFeedCredentialKeychain(service: keychainService),
         defaults: UserDefaults = .standard) {
        self.keychain = keychain
        self.defaults = defaults
    }

    // MARK: - Pure decisions

    /// A set applies only when it is strictly newer than the last one applied, so a stale set the system
    /// delivers late can't overwrite a newer one. Nothing applied yet accepts any version.
    static func accepts(version: Int64, lastApplied: Int64?) -> Bool {
        guard let lastApplied else { return true }
        return version > lastApplied
    }

    /// What replacing `stored` (the feed URLs now in the Keychain) with `incoming` takes: every incoming
    /// login is written, because its username or password may have changed, and every stored feed URL
    /// that isn't incoming is deleted.
    static func diff(stored: Set<String>, incoming: [WatchWireFormat.FeedCredential])
        -> (upserts: [WatchWireFormat.FeedCredential], deletes: Set<String>) {
        (incoming, stored.subtracting(incoming.map(\.feedUrl)))
    }

    // MARK: - Store

    /// Replaces every stored login with `set`'s, unless `set` isn't newer than the last one applied. An empty
    /// `set` is a real answer and wipes every login.
    /// - Returns: `false`, with nothing changed, when the set is refused as not newer; `true` once it is applied.
    @discardableResult
    func replaceAll(with set: WatchWireFormat.FeedCredentialSet) -> Bool {
        lock.lock(); defer { lock.unlock() }

        guard Self.accepts(version: set.version, lastApplied: lastAppliedVersion()) else {
            Self.logger.info("Ignored feed logins version \(set.version): not newer than the one applied")
            return false
        }

        let plan = Self.diff(stored: Set(keychain.accounts()), incoming: set.items)
        var failedUpserts = 0
        for credential in plan.upserts {
            if !keychain.upsert(credential) { failedUpserts += 1 }
        }
        for account in plan.deletes {
            keychain.delete(account: account)
        }
        defaults.set(NSNumber(value: set.version), forKey: Self.versionDefaultsKey)

        Self.logger.info("Applied feed logins version \(set.version): \(plan.upserts.count) written (\(failedUpserts) failed), \(plan.deletes.count) removed")
        return true
    }

    /// The login stored for `feedUrl`, or nil when the Watch has none for that feed.
    func credential(forFeedUrl feedUrl: String) -> WatchWireFormat.FeedCredential? {
        lock.lock(); defer { lock.unlock() }
        return keychain.read(account: feedUrl)
    }

    /// Read as `NSNumber`, never `integer(forKey:)`: `Int` is 32 bits on some Watch hardware, and a missing
    /// key must stay distinct from version 0.
    private func lastAppliedVersion() -> Int64? {
        (defaults.object(forKey: Self.versionDefaultsKey) as? NSNumber)?.int64Value
    }
}
