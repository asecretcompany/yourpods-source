import SwiftUI

/// The Share menu's Enhanced share item, directly after Share Episode on the episode screen and the full player,
/// as on the web. Drawn only while Ultra is on and the store offers it (`UltraStore.enhancedShareOffer`); a Mac sheet window nobody
/// seeded has no store key, so it draws nothing there. The parent reads nothing of Ultra: this view is the one that consults the store.
/// It also draws nothing until the share menu's `enhancedShareFeedLogin(podcastUrl:)` has answered, off the main actor, that no feed
/// login is stored for this episode's feed: a feed with one would make no create.
struct EnhancedShareMenuItem: View {
    /// Share Episode's request: the whole episode, from the start.
    let request: ShareRequest
    #if os(iOS)
    let anchor: SharePresentationAnchor
    #endif
    @Environment(\.ultraStore) private var ultraStore
    @Environment(\.enhancedShareFeedLogin) private var feedLogin

    var body: some View {
        if let store = ultraStore, store.isEnabled,
           let subject = UltraSubject(podcastUrl: request.podcastUrl, guid: request.episodeGuid, audioUrl: request.episodeUrl),
           let offer = store.enhancedShareOffer(
               for: subject, feedLogin: feedLogin?.podcastUrl == request.podcastUrl ? feedLogin?.presence : nil) {
            Button {
                Task { @MainActor in
                    let result = await ShareLinkBuilder.shared.makeEnhancedItems(for: request)
                    if let left = result.enhancedLeft { store.noteEnhancedSharesLeft(left) }
                    #if os(iOS)
                    SharePresenter.present(result.outcome, from: anchor)
                    #else
                    SharePresenter.present(result.outcome)
                    #endif
                }
            } label: {
                Label {
                    Text(EnhancedShareCopy.menuTitle)
                    Text(EnhancedShareCopy.subtitle(offer))
                } icon: { Image(systemName: "sparkles") }
            }
            .accessibilityHint(EnhancedShareCopy.hint)
        }
    }
}

/// The stored-feed-login answer for one feed, with the feed it answers for, so an answer for an earlier episode's feed is never read
/// as this one's.
struct EnhancedShareFeedLogin: Equatable, Sendable {
    let podcastUrl: String
    let presence: FeedCredentialPresence
}

extension EnvironmentValues {
    /// The share menu's feed-login answer for `EnhancedShareMenuItem`; nil until it is read.
    @Entry var enhancedShareFeedLogin: EnhancedShareFeedLogin? = nil
}

extension View {
    /// Reads, off the main actor, whether a feed login is stored for the feed the Enhanced share item would share, and hands the
    /// answer to the item. Put on the share menu itself, which is on screen before the menu opens, so the item's content needs no
    /// task of its own. Reads nothing while Ultra is off.
    func enhancedShareFeedLogin(podcastUrl: String?) -> some View {
        modifier(EnhancedShareFeedLoginReader(podcastUrl: podcastUrl))
    }
}

private struct EnhancedShareFeedLoginReader: ViewModifier {
    let podcastUrl: String?
    @Environment(\.ultraStore) private var ultraStore
    @State private var answer: EnhancedShareFeedLogin?

    private struct Key: Equatable {
        let podcastUrl: String?
        let ultraOn: Bool
    }

    func body(content: Content) -> some View {
        content
            .environment(\.enhancedShareFeedLogin, answer)
            .task(id: Key(podcastUrl: podcastUrl, ultraOn: ultraStore?.isEnabled == true)) {
                guard ultraStore?.isEnabled == true, let podcastUrl, !podcastUrl.isEmpty else { return }
                let presence = await ShareLinkBuilder.shared.feedLogin(for: podcastUrl)
                guard !Task.isCancelled else { return }
                answer = EnhancedShareFeedLogin(podcastUrl: podcastUrl, presence: presence)
            }
    }
}
