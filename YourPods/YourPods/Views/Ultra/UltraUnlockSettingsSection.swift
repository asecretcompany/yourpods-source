import SwiftUI

/// The unlock switch of Settings: "Unlock without confirming", bound to the synced key
/// `ultraInstantUnlock`, global only. Off (the default) asks the listener to confirm before an unlock spends allowance, with the
/// native dialog of the unlock card; on, one tap unlocks. The footer is the explanation, and it is the switch's VoiceOver hint too.
///
/// The section is not the gate: `SettingsView` builds it inside `if ultraStore?.isEnabled == true`, in the YourPods Ultra pane before the
/// Topics section, its one call site (`UltraDarkGuardTests`). It writes the property and nothing more; the next sync cycle's settings
/// step diffs the payload against its base and sends the changed key.
///
/// English is this app's, not the web's (the web's switch is about a press that has to last): both strings are the ruled replacements,
/// and the footer says what the switch does in both of its positions. VoiceOver: the switch is named and hinted.
struct UltraUnlockSettingsSection: View {
    @Environment(SettingsManager.self) private var settings

    var body: some View {
        Section {
            Toggle(Self.title, isOn: UltraUnlockSettings.instantBinding(settings))
                .accessibilityLabel(Self.title)
                .accessibilityHint(Self.hint)
        } footer: {
            Text(Self.hint)
        }
    }

    // MARK: Words

    private static var title: String {
        String(localized: "ultra.settings.instant", defaultValue: "Unlock without confirming",
               comment: "Label of a switch in Settings (Ultra section). When on, choosing Unlock unlocks an episode at once, without asking to confirm. Spoken by VoiceOver as the switch's name.")
    }

    private static var hint: String {
        String(localized: "ultra.settings.instantHint", defaultValue: "Unlocking an episode uses your allowance straight away. When this is off, unlocking asks you to confirm.",
               comment: "Footer under the switch 'Unlock without confirming' in Settings (Ultra section). The allowance is what the listener's Ultra plan lets them process each period. Never call it credits.")
    }
}

/// The switch's binding, kept out of the view so a test can drive the very binding the switch uses (as `UltraTopicSettings` does for the
/// Next choice). Not isolated to an actor: it only touches the settings owner.
enum UltraUnlockSettings {
    /// The switch's binding. Reading it is a read: an absent key shows off and is not rewritten. Only the listener's choice writes, and
    /// it writes the existing synced key `ultraInstantUnlock` through the settings owner, which the next sync cycle's settings step
    /// diffs against its base and sends, as it does for every other synced switch.
    static func instantBinding(_ settings: SettingsManager) -> Binding<Bool> {
        Binding(get: { settings.ultraInstantUnlock }, set: { settings.ultraInstantUnlock = $0 })
    }
}
