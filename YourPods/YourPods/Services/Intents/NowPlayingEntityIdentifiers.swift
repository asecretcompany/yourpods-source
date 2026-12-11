import AppIntents
import MediaPlayer

/// Maps whole-episode queue snapshots to the existing Siri and Shortcuts identities.
@MainActor
enum NowPlayingEntityIdentifiers {
    static func entityIdentifiers(for item: QueueItem) -> [EntityIdentifier] {
        guard item.canPublishSystemFeedIdentity else { return [] }
        return [
            EntityIdentifier(for: EpisodeEntity.self, identifier: "\(item.podcastUrl)|\(item.id)"),
            EntityIdentifier(for: PodcastEntity.self, identifier: item.podcastUrl),
        ]
    }

    @available(iOS 27, macOS 27, *)
    static func mediaPlayerIdentifiers(
        for item: QueueItem,
        makeIdentifier: (EntityIdentifier) -> MPAppEntityIdentifier? = {
            MPAppEntityIdentifier(entityIdentifier: $0)
        }
    ) -> [MPAppEntityIdentifier] {
        var converted: [MPAppEntityIdentifier] = []
        for identifier in entityIdentifiers(for: item) {
            guard let value = makeIdentifier(identifier) else { return [] }
            converted.append(value)
        }
        return converted
    }
}
