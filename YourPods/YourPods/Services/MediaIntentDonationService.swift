import Foundation
import os
#if canImport(Intents)
import Intents
#endif

// MARK: - Protocol

/// Abstraction for donating media playback intents to the system.
/// The system uses these donations to surface episodes in Control Center
/// media suggestions (the "recently played" row).
protocol MediaIntentDonating: Sendable {
    /// Donate a playback intent for the given queue item.
    /// Implementations should deduplicate: calling twice with the same item ID
    /// should only donate once.
    func donatePlayback(for item: QueueItem)
}

// MARK: - Donated episode identity

/// What a donated `INMediaItem` identifier names.
///
/// 26.10 identifies an episode by its feed AND guid everywhere (`EpisodeEntity`, Now Playing entity IDs, the
/// schema queries), because two subscribed feeds can share a GUID. The donation used the bare GUID, so tapping the
/// suggestion for one feed's episode could play another feed's copy. It now donates `<feedURL>|<guid>`. A bare
/// GUID is still what donations made by older builds carry, so the continuation accepts that too. Donations only
/// ever happen for publishable feeds (`QueueItem.canPublishSystemFeedIdentity`), so the feed URL in the identifier
/// is never a secret.
enum MediaItemReference: Equatable {
    case episode(feedURL: String, guid: String)
    case legacyGUID(String)

    /// `<feedURL>|<guid>`, with `%` and `|` in the feed URL escaped (`%25`, `%7C`) so the first `|` is always the
    /// separator: URLComponents accepts a `|` in a path, and a split at the first `|` would otherwise name the wrong
    /// feed. Only those two sequences are touched, and `parse` restores exactly them.
    static func identifier(feedURL: String, guid: String) -> String {
        let escaped = feedURL.replacingOccurrences(of: "%", with: "%25").replacingOccurrences(of: "|", with: "%7C")
        return "\(escaped)|\(guid)"
    }

    /// Split at the FIRST `|` (the feed part never contains one unescaped; a GUID may). The head must be an absolute
    /// http(s) URL with a host once unescaped, otherwise this is a legacy GUID that merely contains a pipe. A legacy
    /// URL-shaped GUID with a pipe still parses as a composite here; `PodcastManager
    /// .subscribedEpisode(forMediaItemIdentifier:)` falls back to the whole string when the head names no subscribed feed.
    static func parse(_ identifier: String) -> MediaItemReference {
        guard let bar = identifier.firstIndex(of: "|") else { return .legacyGUID(identifier) }
        let feedURL = String(identifier[..<bar]).replacingOccurrences(of: "%7C", with: "|")
            .replacingOccurrences(of: "%25", with: "%")
        let guid = String(identifier[identifier.index(after: bar)...])
        guard !guid.isEmpty, let components = URLComponents(string: feedURL),
              ["http", "https"].contains(components.scheme?.lowercased() ?? ""),
              let host = components.host, !host.isEmpty else { return .legacyGUID(identifier) }
        return .episode(feedURL: feedURL, guid: guid)
    }
}

// MARK: - Production Implementation

/// Donates `INPlayMediaIntent` interactions to the system so episodes
/// appear in Control Center / Lock Screen media suggestions.
///
/// `INPlayMediaIntent`, `INMediaItem` and `INImage` are unavailable on macOS
/// even though `Intents` itself imports there — `canImport(Intents)` is true
/// but the media classes do not exist. The donation body is therefore gated
/// on `os(iOS)`, while the type and its `MediaIntentDonating` conformance stay
/// cross-platform so `AudioManager.mediaIntentDonor` and `YourPodsApp` compile
/// unchanged. On macOS donation is a no-op; there is no Control Center media
/// suggestions surface to donate to.
// Concurrency-safety: `lastDonatedId` (iOS only) has no lock. It is touched only by `donatePlayback`,
// whose production caller is `AudioManager` on the main actor, so access is serial.
// That confinement comes from the caller, not the type; on macOS the type holds no state.
final class MediaIntentDonationService: MediaIntentDonating, @unchecked Sendable {
    #if os(iOS)
    /// The last episode (`<feedURL>|<guid>`) that was donated, used to prevent duplicate donations when the user
    /// pauses/resumes the same episode. The pair, not the GUID: another feed's episode with the same GUID is a
    /// different episode and must not be suppressed (or suppress the next donation of this one).
    private var lastDonatedId: String?
    private let interactionDonor: (INInteraction) -> Void
    private static let logger = Logger(subsystem: "com.yourpods", category: "media-intents")

    private let interactionPurger: @Sendable () async throws -> Void

    /// Injectable system boundaries for observing the real producer without donating, or deleting, in tests.
    init(interactionDonor: ((INInteraction) -> Void)? = nil,
         interactionPurger: (@Sendable () async throws -> Void)? = nil) {
        self.interactionDonor = interactionDonor ?? { interaction in
            interaction.donate { error in
                if error != nil { Self.logger.error("Media intent donation failed") }
            }
        }
        self.interactionPurger = interactionPurger ?? {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                INInteraction.deleteAll { error in
                    if let error { continuation.resume(throwing: error) } else { continuation.resume() }
                }
            }
        }
    }

    /// Records that the 26.8/26.9 donations have been deleted from the system store.
    static let legacyDonationPurgeKey = "mediaIntentDonations.legacyPurged.v1"

    /// Deletes every donated interaction once, on the first launch of the build that gates donations.
    ///
    /// 26.8 and 26.9 donated ungated: the container identifier was the podcast URL (a secret for a token-URL feed)
    /// and the episode identifier a bare GUID. Those interactions outlive the update in the system store, and nothing
    /// removed them. `INInteraction.deleteAll` is the only bulk removal, so it also clears our other donated
    /// interactions; a public feed donates again on its next play. The flag is recorded only after the delete
    /// succeeded, so a failure is logged, never blocks anything, and is retried on the next launch. Call it off the
    /// launch critical path. The macOS service never donates (the media classes are unavailable there), so there is
    /// nothing to purge on the Mac.
    func purgeLegacyDonationsOnce(defaults: UserDefaults = .standard) async {
        guard !defaults.bool(forKey: Self.legacyDonationPurgeKey) else { return }
        do {
            try await interactionPurger()
            defaults.set(true, forKey: Self.legacyDonationPurgeKey)
            Self.logger.info("Deleted donated media interactions from earlier builds")
        } catch {
            Self.logger.error("Deleting earlier media donations failed; will retry on the next launch: \(error.localizedDescription)")
        }
    }

    /// Creates the `INPlayMediaIntent` for a queue item. Extracted for testability.
    func makePlayMediaIntent(for item: QueueItem) -> INPlayMediaIntent {
        let mediaItem = INMediaItem(
            identifier: MediaItemReference.identifier(feedURL: item.podcastUrl, guid: item.id),
            title: item.title,
            type: .podcastEpisode,
            artwork: item.artworkUrl.flatMap(URL.init(string:)).flatMap { INImage(url: $0) },
            artist: item.podcastTitle
        )

        let container = INMediaItem(
            identifier: item.podcastUrl,
            title: item.podcastTitle,
            type: .podcastShow,
            artwork: nil
        )

        return INPlayMediaIntent(
            mediaItems: [mediaItem],
            mediaContainer: container,
            playShuffled: false,
            playbackRepeatMode: .none,
            resumePlayback: true,
            playbackQueueLocation: .unknown,
            playbackSpeed: nil,
            mediaSearch: nil
        )
    }

    func donatePlayback(for item: QueueItem) {
        // Dedup: don't re-donate the same episode (the feed + GUID pair, not the GUID alone)
        let donatedId = MediaItemReference.identifier(feedURL: item.podcastUrl, guid: item.id)
        guard item.canPublishSystemFeedIdentity, donatedId != lastDonatedId else { return }
        lastDonatedId = donatedId

        let intent = makePlayMediaIntent(for: item)
        let interaction = INInteraction(intent: intent, response: nil)
        interactionDonor(interaction)
    }
    #else
    /// No-op on macOS — see the type documentation.
    func donatePlayback(for item: QueueItem) {}
    #endif
}
