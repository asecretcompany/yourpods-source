import OSLog
import SwiftUI

/// Hosts a tip that points at the playing show's own settings: the per-show skip, speed and sound-option tips.
///
/// It does the three things those tips share, so each tip writes only its own view:
/// - keeps `TipInputs.playingShowIsFollowed` in step with `podcastUrl` (when the show changes, and when the listener
///   follows or unfollows a show);
/// - turns the tip's "Show Settings" action into the show's `PodcastSettingsRoute`;
/// - presents that show's settings sheet.
///
/// `tip` builds the tip itself (a `yourPodsPopoverTip` anchor or a `YourPodsInlineTip` row) and passes it `onAction`.
/// Reads no playback state: hosts sit in bodies that re-render twice a second while audio plays.
struct PlayingShowSettingsTipHost<TipContent: View>: View {
    private static var logger: Logger { Logger(subsystem: "com.yourpods", category: "tips") }

    private let podcastUrl: String?
    private let tip: (_ onAction: @escaping @MainActor @Sendable (String) -> Void) -> TipContent

    @Environment(PodcastManager.self) private var podcastManager
    @State private var settingsPodcast: Podcast?

    init(podcastUrl: String?,
         @ViewBuilder tip: @escaping (_ onAction: @escaping @MainActor @Sendable (String) -> Void) -> TipContent) {
        self.podcastUrl = podcastUrl
        self.tip = tip
    }

    var body: some View {
        let podcastUrl = podcastUrl
        let podcastManager = podcastManager
        let route = $settingsPodcast
        tip { id in
            guard id == TipActionID.showSettings else { return }
            guard let podcast = PodcastSettingsRoute.followedPodcast(feedURL: podcastUrl, in: podcastManager.subscriptions) else {
                Self.logger.info("⟦TIPS⟧ Show Settings: the playing show is no longer followed; no sheet")
                return
            }
            route.wrappedValue = podcast
        }
        .podcastSettingsSheet(item: $settingsPodcast)
        .task(id: podcastUrl) { seedFollowed() }
        .onChange(of: podcastManager.subscriptions.count) { seedFollowed() }
    }

    private func seedFollowed() {
        let followed = PodcastSettingsRoute.followedPodcast(feedURL: podcastUrl, in: podcastManager.subscriptions) != nil
        TipsCenter.shared.setPlayingShowFollowed(followed)
    }
}
