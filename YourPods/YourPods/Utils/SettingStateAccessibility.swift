import Foundation

/// The spoken state of an audio-effect setting (Voice Boost, Normalize Loudness): the VoiceOver value of the global switch in
/// Settings and of the per-podcast picker in a podcast's settings sheet.
///
/// Each word is a `String(localized:defaultValue:)`, not a catalog key handed to `.accessibilityValue` as a literal. SwiftUI
/// binds such a literal to `LocalizedStringKey`, which has no default value, and the compiled English table has no entry for
/// `settings.toggle.on` or `.off` (their English units are in state `new`), so in English VoiceOver spoke the key itself.
/// The same keys and words as the picker rows, so VoiceOver reads what the picker shows.
enum SettingStateAccessibility {
    /// "On" or "Off", for a switch.
    static func value(isOn: Bool) -> String {
        isOn
            ? String(localized: "settings.toggle.on", defaultValue: "On",
                     comment: "Picker option meaning this setting is enabled for this podcast, shown next to 'Off' and 'Default'. The STATE of a switch, not the preposition.")
            : String(localized: "settings.toggle.off", defaultValue: "Off",
                     comment: "Picker option meaning this setting is disabled for this podcast, shown next to 'On' and 'Default'. The STATE of a switch, not the preposition.")
    }

    /// "On", "Off" or "Global Setting" (no override: the podcast follows the global setting), for the per-podcast picker.
    static func value(override: Bool?) -> String {
        guard let override else { return String(localized: "Global Setting") }
        return value(isOn: override)
    }
}
