import SwiftUI

/// Reads which per-show settings the library already uses and tells `TipsCenter`, so a tip about a per-show setting the
/// listener has already set never shows.
///
/// A zero-size view of its own, placed behind `ContentView`: reading `subscriptions` here keeps the root body from
/// observing the library. It reads only when the scene is active, and again when the library's size changes or a
/// background write reloads it (`libraryReloadCount` does not move on the first load, so the count is in the key too).
struct TipsLibraryObserver: View {
    @Environment(PodcastManager.self) private var podcastManager
    @Environment(\.scenePhase) private var scenePhase

    private struct Key: Equatable {
        let count: Int
        let reloads: Int
        let active: Bool
    }

    var body: some View {
        Color.clear
            .frame(width: 0, height: 0)
            .accessibilityHidden(true)
            .task(id: Key(count: podcastManager.subscriptions.count, reloads: podcastManager.libraryReloadCount,
                          active: scenePhase == .active)) {
                guard scenePhase == .active else { return }
                TipsCenter.shared.applyLibraryState(ShowSettingsUsage(podcastManager.subscriptions.map(\.settings)))
            }
    }
}
