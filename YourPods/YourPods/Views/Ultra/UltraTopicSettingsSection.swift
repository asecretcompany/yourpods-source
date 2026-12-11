import SwiftUI

/// The Topics section of Settings: two switches and a choice for the synced keys `ultraTopicJumpNote`,
/// `ultraTopicJumpSound` and `ultraTopicNext`, global only. How a topic plays when it jumps from one part to a later stretch of
/// the episode.
///
/// The section is not the gate: `SettingsView` builds it inside `if ultraStore?.isEnabled == true`, its one call site
/// (`UltraDarkGuardTests`). It writes the property and nothing more; the next sync cycle's settings step diffs the payload against
/// its base and sends the changed key, as it does for every other synced switch.
///
/// English is the web's, verbatim (`en/ultra.ts`: `topics.settingNote` … `settingNextItem`), and so are the five translations
/// where the web has the string, except where the app's glossary and own words win (German "Folge"; Up Next as Italian and
/// Dutch call it here). The footer is this app's. VoiceOver: each switch is named and hinted (the hint is the caption under it);
/// the picker is native and speaks its title and its selection.
struct UltraTopicSettingsSection: View {
    @Environment(SettingsManager.self) private var settings

    var body: some View {
        Section {
            Toggle(isOn: Binding(
                get: { settings.ultraTopicJumpNote },
                set: { settings.ultraTopicJumpNote = $0 }
            )) {
                Self.titleAndHint(Self.noteTitle, Self.noteHint)
            }
            .accessibilityLabel(Self.noteTitle)
            .accessibilityHint(Self.noteHint)

            Toggle(isOn: Binding(
                get: { settings.ultraTopicJumpSound },
                set: { settings.ultraTopicJumpSound = $0 }
            )) {
                Self.titleAndHint(Self.soundTitle, Self.soundHint)
            }
            .accessibilityLabel(Self.soundTitle)
            .accessibilityHint(Self.soundHint)

            // An unknown stored word shows "Next part of the topic" selected and stays stored until the listener picks.
            Picker(Self.nextTitle, selection: UltraTopicSettings.nextBinding(settings)) {
                Text(Self.nextPartTitle).tag(UltraTopicSettings.nextPart)
                Text(Self.nextItemTitle).tag(UltraTopicSettings.nextItem)
            }
        } header: {
            Label(UltraResultsCopy.topicsHeading, systemImage: "sparkles")
        } footer: {
            Text(Self.footer)
        }
    }

    private static func titleAndHint(_ title: String, _ hint: String) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(title)
            Text(hint)
                .font(.caption)
                .foregroundStyle(.secondary)
        }
    }

    // MARK: Words

    private static var noteTitle: String {
        String(localized: "ultra.topics.settingNote", defaultValue: "Note at a topic’s jump",
               comment: "Title of a switch in Settings, Topics section (Ultra accounts only). A topic is a subject an episode tells start to finish, in parts; when it skips from one part to a later stretch of the episode that is a jump. The switch turns the on-screen and spoken note at a jump on or off. Keep it short.")
    }

    private static var noteHint: String {
        String(localized: "ultra.topics.settingNoteHint", defaultValue: "Shows \"Later in the episode\" when a topic skips ahead.",
               comment: "Explanation under the note switch, spoken as its VoiceOver hint. The text in double quotes is the note itself: it must match this app's 'Later in the episode' string (key ultra.topic.laterInEpisode) in your language.")
    }

    private static var soundTitle: String {
        String(localized: "ultra.topics.settingSound", defaultValue: "Sound at a topic’s jump",
               comment: "Title of a switch in Settings, Topics section (Ultra accounts only). The switch turns the short chime that plays when a topic jumps to a later stretch of the episode on or off. Keep it short.")
    }

    private static var soundHint: String {
        String(localized: "ultra.topics.settingSoundHint", defaultValue: "Plays a short chime when a topic skips ahead.",
               comment: "Explanation under the chime switch, spoken as its VoiceOver hint.")
    }

    private static var nextTitle: String {
        String(localized: "ultra.topics.settingNext", defaultValue: "Next during a topic",
               comment: "Title of a choice in Settings, Topics section (Ultra accounts only): what the Next button does while a topic is playing. The choices are 'Next part of the topic' and 'Next item in Up Next'.")
    }

    private static var nextPartTitle: String {
        String(localized: "ultra.topics.settingNextPart", defaultValue: "Next part of the topic",
               comment: "A choice for what Next does during a topic: go to the topic's next part.")
    }

    private static var nextItemTitle: String {
        String(localized: "ultra.topics.settingNextItem", defaultValue: "Next item in Up Next",
               comment: "A choice for what Next does during a topic: leave the topic and go to the next episode or clip in Up Next. 'Up Next' is the Queue screen name: use this app's own translation of it, as in the 'Up Next' string.")
    }

    private static var footer: String {
        String(localized: "ultra.topics.settingsFooter", defaultValue: "How a topic plays when it jumps to a later part of the episode.",
               comment: "Footer under the Topics section in Settings (Ultra accounts only), explaining the three controls above it as a group. A topic is a subject an episode tells start to finish, in parts; a jump is when it skips from one part to a later stretch of the episode. Use the same words for 'topic', 'part' and 'episode' as the other Ultra strings.")
    }
}
