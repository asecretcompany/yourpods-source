import Foundation
import os

/// Ultra, vote, session and offer calls for an Ultra-only account. Deliberately NOT a `SyncClient`.
///
/// In Ultra-only mode the listener's library syncs elsewhere (Vault, gPodder, Nextcloud) and the saved YourPods profile is used
/// for Ultra alone. This actor is the only form in which that account's client leaves
/// `UltraAccountResolver`: it wraps a private `YourPodsProClient` and forwards only the calls on the Ultra account's wire
/// allow-list, so the type system, not a convention, keeps Pro sync calls off the account. It conforms to no sync protocol and
/// cannot be cast back to the Pro client. `UltraAccountClientGuardTests` pins both.
actor UltraAccountClient: UltraAPI, UltraVoteAPI, UltraAccountAPI, YourPodsAccountAPI {
    private static let logger = Logger(subsystem: "com.yourpods", category: "ultra")

    /// The wrapped client. Private, and read only by the forwards below and `installHooks`.
    private let client: YourPodsProClient

    init(client: YourPodsProClient) {
        self.client = client
    }

    // MARK: - UltraAPI

    func unlock(feedUrl: String, guid: String?, enclosureUrl: String?) async throws -> UltraEpisodeAnswer {
        try await client.unlock(feedUrl: feedUrl, guid: guid, enclosureUrl: enclosureUrl)
    }

    func feedEpisodes(feedUrl: String) async throws -> UltraFeedEpisodes {
        try await client.feedEpisodes(feedUrl: feedUrl)
    }

    func episode(feedUrl: String, guid: String?, enclosureUrl: String?) async throws -> UltraEpisodeAnswer? {
        try await client.episode(feedUrl: feedUrl, guid: guid, enclosureUrl: enclosureUrl)
    }

    func requests(limit: Int) async throws -> UltraRequestsAnswer {
        try await client.requests(limit: limit)
    }

    func credits() async throws -> UltraCredits {
        try await client.credits()
    }

    func follows() async throws -> [UltraFollow] {
        try await client.follows()
    }

    func follow(feedUrl: String) async throws -> UltraFollow {
        try await client.follow(feedUrl: feedUrl)
    }

    func unfollow(feedUrl: String) async throws -> Bool {
        try await client.unfollow(feedUrl: feedUrl)
    }

    func clipPlayed(clipId: String, at: Date) async throws {
        try await client.clipPlayed(clipId: clipId, at: at)
    }

    func showcase() async throws -> [UltraShowcaseFeed] {
        try await client.showcase()
    }

    // MARK: - UltraVoteAPI

    func submitVote(_ vote: UltraVote) async throws -> UltraFeedbackVote {
        try await client.submitVote(vote)
    }

    // MARK: - UltraAccountAPI and YourPodsAccountAPI

    /// `GET /account/ultra`.
    func accountUltra() async throws -> AccountUltraOffer {
        try await client.accountUltra()
    }

    /// `DELETE /account/ultra/history`.
    func deleteUltraHistory() async throws -> UltraHistoryPurgeAnswer {
        try await client.deleteUltraHistory()
    }

    /// `POST /auth/session`.
    func validateSession() async throws -> ProSessionResponse {
        try await client.validateSession()
    }

    /// Never sent. `POST /auth/sync-unlock` is not on the allow-list: an Ultra-only account's Pro does not unlock the device's
    /// own sync, so this account never carries a Sync Unlock proof.
    func submitSyncUnlockProof(_ proof: SyncUnlockProof) async throws -> SyncUnlockProofResult {
        Self.logger.info("⟦ULTRA⟧ refused a Sync Unlock proof on the Ultra-only account: not on its allow-list")
        throw YourPodsProError.requestCancelled
    }

    // MARK: - Hooks

    /// Installs the account-lock and rate-limit reports on the wrapped client, as `PodcastManager.setSyncClient` does for the
    /// wired one (a locked account or a 429 behaves the same in both modes). Synchronous, so the resolver installs
    /// them before it hands the facade out.
    nonisolated func installHooks(onAccountLocked: @escaping @Sendable () -> Void,
                                  onRateLimited: @escaping @Sendable (Int) -> Void) {
        client.accountLockHook.set(onAccountLocked)
        client.rateLimitHook.set(onRateLimited)
    }
}
