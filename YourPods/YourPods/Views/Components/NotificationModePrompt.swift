import SwiftUI

extension View {
    /// The "How would you like to receive notifications?" choice that follows turning on new-episode notifications:
    /// "All Podcasts" turns them on for every followed show, "Let Me Choose" leaves each show off, and both then ask for the
    /// system's permission. Cancel turns the setting off again. Shared by the Settings switch and the Library's tip.
    func notificationModePrompt(isPresented: Binding<Bool>) -> some View {
        modifier(NotificationModePrompt(isPresented: isPresented))
    }
}

private struct NotificationModePrompt: ViewModifier {
    @Binding var isPresented: Bool
    @Environment(PodcastManager.self) private var podcastManager
    @Environment(SettingsManager.self) private var settings

    func body(content: Content) -> some View {
        content
            .confirmationDialog(
                "How would you like to receive notifications?",
                isPresented: $isPresented,
                titleVisibility: .visible
            ) {
                Button("All Podcasts") {
                    podcastManager.enableNotificationsForAllPodcasts()
                    Task {
                        await NewEpisodeNotificationService.shared.requestPermissionIfNeeded()
                    }
                }
                Button("Let Me Choose") {
                    // Toggle stays on; podcasts stay at default (silent).
                    Task {
                        await NewEpisodeNotificationService.shared.requestPermissionIfNeeded()
                    }
                }
                Button("Cancel", role: .cancel) {
                    // Revert — user changed their mind
                    settings.newEpisodeNotificationsEnabled = false
                }
            } message: {
                Text("\"All Podcasts\" enables notifications for every podcast you're subscribed to. \"Let Me Choose\" keeps them off — turn on per podcast in Library → Podcast → Listening Profile.")
            }
    }
}
