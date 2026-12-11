import SwiftUI

/// The global half of the source pickers: which version of a transcript and which version of chapters
/// opens first when an episode has more than one and neither a podcast override nor the one-off switch says otherwise. Synced keys
/// `ultraTranscriptSource` and `ultraChaptersSource`, global. The per-podcast half and the shared helpers are in
/// `UltraPodcastSettingsSection.swift`.
extension UltraSourceSettings {
    /// The global picker's binding (as the web's `UltraSettingsSection`: `ultraSourceValue(raw, kind) ?? 'ultra'`).
    /// Get: `UltraSourceResolver.value(raw, kind:) ?? .ultra`, so an unset key, an unknown word and a chapters `mine` all show Ultra,
    /// and a read never writes. Set: writes the choice's wire word to the settings owner's raw key, and the next sync cycle's settings
    /// step pushes the changed key, as for every other synced switch.
    ///
    /// A global null is never written from here: on `PATCH /settings/profile` a null is a stored value, not a delete,
    /// so this picker has no way back to unset, and every pick is a word. The Mac's "prefer generated" is never written either.
    static func globalBinding(_ settings: SettingsManager, kind: UltraSourceKind) -> Binding<UltraSource> {
        Binding(
            get: {
                let stored = kind == .transcript ? settings.ultraTranscriptSourceRaw : settings.ultraChaptersSourceRaw
                return UltraSourceResolver.value(stored, kind: kind) ?? .ultra
            },
            set: { pick in
                if kind == .transcript { settings.ultraTranscriptSourceRaw = pick.rawValue } else { settings.ultraChaptersSourceRaw = pick.rawValue }
            }
        )
    }
}

/// The global pickers in Settings (YourPods Ultra pane): the transcript's and the chapters', over `UltraSourceSettings.globalBinding`. There is
/// no Global Setting row: this IS the global setting.
///
/// The section is not the gate: `SettingsView` builds it inside `if ultraStore?.isEnabled == true`, in the YourPods Ultra pane after the
/// allowance, its one call site (`UltraDarkGuardTests`). It writes the property and nothing more.
///
/// Words are the per-podcast section's and the source switch's, so none is new. VoiceOver: each picker is named by its title, speaks its
/// selection and carries the footer as its hint; the Mac operates both with the arrow keys and shows the hint as the tooltip.
struct UltraSourceSettingsSection: View {
    @Environment(SettingsManager.self) private var settings

    var body: some View {
        let transcript = UltraSourceSettings.globalBinding(settings, kind: .transcript)
        let chapters = UltraSourceSettings.globalBinding(settings, kind: .chapters)
        Section {
            Picker(UltraSourceSettings.transcriptTitle, selection: transcript) {
                ForEach(UltraSourceSettings.choices(for: .transcript), id: \.self) { source in
                    Text(UltraSourceSettings.title(of: source)).tag(source)
                }
            }
            .accessibilityValue(transcript.wrappedValue == .ultra ? "ultra.source.ultra" : (transcript.wrappedValue == .publisher ? "ultra.source.publisher" : "ultra.source.mine"))
            .accessibilityHint("ultra.podcast.hint")
            .macTooltip("ultra.podcast.hint")

            Picker(UltraSourceSettings.chaptersTitle, selection: chapters) {
                ForEach(UltraSourceSettings.choices(for: .chapters), id: \.self) { source in
                    Text(UltraSourceSettings.title(of: source)).tag(source)
                }
            }
            .accessibilityValue(chapters.wrappedValue == .ultra ? "ultra.source.ultra" : (chapters.wrappedValue == .publisher ? "ultra.source.publisher" : "ultra.source.mine"))
            .accessibilityHint("ultra.podcast.hint")
            .macTooltip("ultra.podcast.hint")
        } header: {
            Label(UltraSourceSettings.heading, systemImage: "sparkles")
        } footer: {
            Text(UltraSourceSettings.hint)
        }
    }
}
