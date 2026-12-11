import SwiftUI

/// The gauge switch of Settings: "Show allowance gauge", bound to the synced key `ultraGauge`,
/// global only. Off (the default) draws no ring; on draws the allowance ring in the app's chrome, and Home's allowance section draws
/// it in place of its bar. The footer says where the ring appears, and it is the switch's VoiceOver hint too.
///
/// The section is not the gate: `SettingsView` builds it inside `if ultraStore?.isEnabled == true`, in the YourPods Ultra pane between
/// the unlock switch and the Topics section (the web's order), its one call site (`UltraDarkGuardTests`). It writes the property and
/// nothing more; the next sync cycle's settings step diffs the payload against its base and sends the changed key, which is left out
/// of every push until the listener first touches the switch.
///
/// The title is the web's; the hint is the web's sentence with iOS's placements (both from `UltraGaugeCopy`). VoiceOver: the switch is
/// named and hinted.
struct UltraGaugeSettingsSection: View {
    @Environment(SettingsManager.self) private var settings

    var body: some View {
        Section {
            Toggle(UltraGaugeCopy.settingsTitle, isOn: UltraGaugeSettings.binding(settings))
                .accessibilityLabel(UltraGaugeCopy.settingsTitle)
                .accessibilityHint(UltraGaugeCopy.settingsHint)
        } footer: {
            Text(UltraGaugeCopy.settingsHint)
        }
    }
}

/// The switch's binding, kept out of the view so a test can drive the very binding the switch uses (as `UltraUnlockSettings` does for the
/// unlock switch). Not isolated to an actor: it only touches the settings owner.
enum UltraGaugeSettings {
    /// The switch's binding. Reading it is a read: an absent key shows off and is not rewritten. Only the listener's choice writes, and
    /// it writes the synced key `ultraGauge` through the settings owner, which the next sync cycle's settings step diffs against its
    /// base and sends, as it does for every other synced switch.
    static func binding(_ settings: SettingsManager) -> Binding<Bool> {
        Binding(get: { settings.ultraGauge }, set: { settings.ultraGauge = $0 })
    }
}
