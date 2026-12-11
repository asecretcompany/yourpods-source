import SwiftUI

/// The News from YourPods switch in Settings › Sync & Account. It decides for itself whether it
/// shows: only with no YourPods account (`AnnouncementFetchPolicy.showsNewsSwitch`), read through `AnnouncementGateInputs.read(from:)`,
/// the reader the fetch gate uses, so the row and the gate never disagree. Reading the active profile there makes the row redraw on
/// a switch of account.
///
/// On asks for one refresh, through the store's held foreground refresh (a background cancels it). Off closes the gate at once, so
/// the card stops showing news and no further request is made, and cancels a refresh in flight.
struct NewsFromYourPodsSettingsRow: View {
    @Environment(SettingsManager.self) private var settings
    @Environment(\.announcementStore) private var store

    var body: some View {
        if AnnouncementFetchPolicy.showsNewsSwitch(AnnouncementGateInputs.read(from: settings)) {
            Section {
                Toggle(isOn: Binding(get: { settings.newsFromYourPodsOptIn }, set: { on in
                    settings.newsFromYourPodsOptIn = on
                    if on { store?.appBecameActive() } else { store?.newsFromYourPodsTurnedOff() }
                })) {
                    Text(WhatsNewCopy.newsSwitch)
                }
            } footer: {
                Text(WhatsNewCopy.newsSwitchFooter)
            }
        }
    }
}
