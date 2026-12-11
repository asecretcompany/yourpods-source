import SwiftUI
import OSLog

private struct EpisodeDragStoreKey: EnvironmentKey {
    static let defaultValue: EpisodeDragStore? = nil
}

extension EnvironmentValues {
    var episodeDragStore: EpisodeDragStore? {
        get { self[EpisodeDragStoreKey.self] }
        set { self[EpisodeDragStoreKey.self] = newValue }
    }
}

/// Queue identity only; native OS27 session types stay inside the availability wrapper.
enum EpisodeDropDestination {
    case before(String)
    case end
}

/// Gesture-time eligibility only. Completion validates the retained source again.
/// No queue preparation, credentials or model fetches occur while starting a drag.
@MainActor
enum EpisodeDragPreparation {
    static func eligible(_ source: EpisodeDragSource, currentID: String?, subscriptions: [Podcast],
                         isFavorite: (String) -> Bool,
                         favoriteSnapshot: (String) -> FavoriteEpisodeSnapshot?) -> EpisodeDragSource? {
        let id: String
        let audioURL: String
        let feedURL: String
        switch source {
        case .episode(let episode):
            guard episode.modelContext != nil, !episode.isDeleted,
                  let podcast = episode.podcast,
                  podcast.modelContext != nil, !podcast.isDeleted,
                  subscriptions.contains(where: { $0 === podcast }),
                  let audio = episode.audioUrl else { return nil }
            id = episode.guid
            audioURL = audio
            feedURL = podcast.url
        case .preview(let item):
            guard item.startSec == nil, item.endSec == nil else { return nil }
            id = item.id
            audioURL = item.audioUrl
            feedURL = item.podcastUrl
        case .favorite(let guid):
            guard isFavorite(guid), let snapshot = favoriteSnapshot(guid),
                  let audio = snapshot.episodeUrl, let feed = snapshot.podcastUrl else { return nil }
            id = guid
            audioURL = audio
            feedURL = feed
        }
        guard !id.isEmpty, !audioURL.isEmpty, !feedURL.isEmpty, id != currentID else { return nil }
        return source
    }
}

private struct EpisodeDragSourceModifier: ViewModifier {
    @Environment(\.episodeDragStore) private var store
    @Environment(SettingsManager.self) private var settings: SettingsManager?
    @Environment(PlayerManager.self) private var player: PlayerManager?
    @Environment(PodcastManager.self) private var podcasts: PodcastManager?
    @Environment(DownloadManager.self) private var downloads: DownloadManager?
    let source: () -> EpisodeDragSource?

    @ViewBuilder
    func body(content: Content) -> some View {
        if #available(iOS 27, macOS 27, *) {
            content.draggable(EpisodeDragPayload.self) {
                guard let store, let settings, let player, let podcasts, let source = source() else { return nil }
                guard let eligible = EpisodeDragPreparation.eligible(
                    source, currentID: player.audioManager.currentItem?.id, subscriptions: podcasts.subscriptions,
                    isFavorite: { podcasts.episodeActionSync.isFavorite(guid: $0) },
                    favoriteSnapshot: { podcasts.episodeActionSync.favoriteSnapshot(guid: $0) }
                ) else { return nil }
                let token = store.register(eligible, profileID: settings.activeProfileId)
                return EpisodeDragPayload(token: token, file: fileExport(for: eligible, podcasts: podcasts))
            }
        } else {
            content
        }
    }

    /// On the Mac, a downloaded episode can also be dropped in Finder as its audio file. A lookup in the
    /// download manager's in-memory map, made when the drag starts: no file I/O until a drop asks for it.
    private func fileExport(for source: EpisodeDragSource, podcasts: PodcastManager) -> EpisodeFileExport? {
        #if os(macOS)
        guard let downloads else { return nil }
        switch source {
        case .episode(let episode):
            return EpisodeFileExport(download: downloads.localUrl(for: episode.guid),
                                     podcast: episode.podcast?.title, episode: episode.title)
        case .preview(let item):
            return EpisodeFileExport(download: downloads.localUrl(for: item.id),
                                     podcast: item.podcastTitle, episode: item.title)
        case .favorite(let guid):
            let snapshot = podcasts.episodeActionSync.favoriteSnapshot(guid: guid)
            return EpisodeFileExport(download: downloads.localUrl(for: guid),
                                     podcast: snapshot?.podcastTitle, episode: snapshot?.title)
        }
        #else
        return nil
        #endif
    }
}

private struct EpisodeDropTargetModifier: ViewModifier {
    @Environment(\.episodeDragStore) private var store
    let queueIsEmpty: () -> Bool
    let receive: ([EpisodeDragToken], EpisodeDropDestination) -> Void
    private let logger = Logger(subsystem: "com.yourpods", category: "queue")

    @ViewBuilder
    func body(content: Content) -> some View {
        if #available(iOS 27, macOS 27, *) {
            content.dropDestination(for: EpisodeDragToken.self, isEnabled: store != nil) { tokens, session in
                guard session.localSession != nil else {
                    logger.debug("⟦episode-drop⟧ rejected sources=\(tokens.count, privacy: .public) reason=nonlocal-session")
                    return
                }
                if let destination = session.reorderDestination(for: QueueItem.self) {
                    switch destination.position {
                    case .before(let id): receive(tokens, .before(id))
                    case .end: receive(tokens, .end)
                    }
                } else {
                    // Without a native placement, only an empty *live* Up Next can mean end.
                    guard queueIsEmpty() else {
                        logger.debug("⟦episode-drop⟧ rejected sources=\(tokens.count, privacy: .public) reason=missing-placement")
                        return
                    }
                    receive(tokens, .end)
                }
            }
        } else {
            content
        }
    }
}

extension View {
    func adaptiveEpisodeDragSource(_ source: @escaping () -> EpisodeDragSource?) -> some View {
        modifier(EpisodeDragSourceModifier(source: source))
    }

    func adaptiveEpisodeDropTarget(queueIsEmpty: @escaping () -> Bool,
                                   receive: @escaping ([EpisodeDragToken], EpisodeDropDestination) -> Void) -> some View {
        modifier(EpisodeDropTargetModifier(queueIsEmpty: queueIsEmpty, receive: receive))
    }
}
