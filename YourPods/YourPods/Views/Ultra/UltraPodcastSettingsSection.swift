import SwiftUI

/// The pickers that choose which version of a transcript or of chapters opens first: Ultra's, the publisher's or, for a transcript, the
/// listener's own. This file is the per-podcast half, and the helpers both halves share.
/// `UltraSourceSettingsSection` is the global half.
///
/// The per-podcast section is the Ultra section of `PodcastSettingsSheet`: `UltraPodcastSettingsSection(settings:) { … }` over the podcast's own
/// settings, with the follow control as its leading row. It is not the gate: the sheet builds it inside `if ultraStore?.isEnabled == true`, its one call site (`UltraDarkGuardTests`,
/// `UltraSurfaceWiringTests`), and it holds no store. The pick is saved by the sheet's Done, and the next sync cycle's settings step
/// pushes the changed key, as for every other per-podcast setting.
///
/// The key semantics:
/// - Nil is Global Setting. An unknown stored word reads as nil too, shows as Global Setting, and is never rewritten: showing a picker is
///   a read, and only the listener's pick writes.
/// - `mine` is a transcript value only. A chapters `mine` reads as nil, and the chapters picker never lists it.
/// - Choosing Global Setting clears the override. After a push the server confirmed, that goes out as an explicit `null`, which deletes the
///   key (`PodcastSettingsPushPayload`; `PodcastSettings.syncedWireKeys` is what makes it clearable).
///
/// English is the web's, verbatim (`podcast.*`), as are the five translations. VoiceOver: each picker is
/// named by its title, speaks its selection and carries the footer as its hint; the Mac operates it with the arrow keys and shows the hint
/// as its tooltip.
enum UltraSourceSettings {
    /// The choices a picker lists, in the fallback order: transcript ultra, publisher, mine; chapters ultra, publisher. The resolver is
    /// what knows that a device makes no chapters, so the list and the reading of a stored word cannot disagree.
    static func choices(for kind: UltraSourceKind) -> [UltraSource] {
        UltraSourceResolver.available(UltraSourceAvailability(ultra: true, publisher: true, mine: true), kind: kind)
    }

    /// One podcast's picker binding. Nil is Global Setting. Get maps an unknown stored word (and a chapters `mine`) to nil and leaves the
    /// stored word alone. Set writes the choice's wire word, or clears the key for nil.
    static func podcastBinding(_ settings: Binding<PodcastSettings>, kind: UltraSourceKind) -> Binding<UltraSource?> {
        Binding(
            get: {
                let stored = kind == .transcript ? settings.wrappedValue.ultraTranscriptSource : settings.wrappedValue.ultraChaptersSource
                return UltraSourceResolver.value(stored, kind: kind)
            },
            set: { pick in
                var next = settings.wrappedValue
                if kind == .transcript { next.ultraTranscriptSource = pick?.rawValue } else { next.ultraChaptersSource = pick?.rawValue }
                settings.wrappedValue = next
            }
        )
    }

    /// The words on a row: the keys of the source switch (`ultra.source.*`), so a source reads the same in a picker and in the switch.
    /// "Ultra" is a product name and is not translated.
    static func title(of source: UltraSource) -> String {
        switch source {
        case .ultra: String(localized: "ultra.source.ultra")
        case .publisher: String(localized: "ultra.source.publisher")
        case .mine: String(localized: "ultra.source.mine")
        }
    }

    // MARK: Words (both halves)

    static var heading: String {
        String(localized: "ultra.podcast.heading", defaultValue: "Ultra",
               comment: "Header of the section in a podcast's settings sheet, and of the group in Settings, that chooses which version of a transcript or of chapters opens first (Ultra accounts only). 'Ultra' is a product name and is not translated.")
    }

    static var transcriptTitle: String {
        String(localized: "ultra.podcast.transcript", defaultValue: "Transcript",
               comment: "Title of a picker (Ultra accounts only) that chooses which version of the transcript opens first: the one Ultra made, the publisher's, or the listener's own. Use the same word as the app's 'Transcript'.")
    }

    static var chaptersTitle: String {
        String(localized: "ultra.podcast.chapters", defaultValue: "Chapters",
               comment: "Title of a picker (Ultra accounts only) that chooses which version of the chapters opens first: the one Ultra made or the publisher's. Use the same word as the app's 'Chapters'.")
    }

    static var hint: String {
        String(localized: "ultra.podcast.hint", defaultValue: "Which one opens first when both exist.",
               comment: "Footer under the transcript and chapters pickers (Ultra accounts only), and their VoiceOver hint. 'Both' are the version Ultra made and the one the publisher supplied; 'one' is whichever of the two the listener picks.")
    }
}

/// The Ultra section of a podcast's settings sheet: a leading row the sheet hands in (the follow control), then a transcript
/// picker and a chapters picker, each led by the Global Setting row. The section stays store-free, so the sheet's call site stays its one gate:
/// what reads the store (the follow control, drawn only for a podcast in the library) is built by the sheet and passed in.
struct UltraPodcastSettingsSection<Leading: View>: View {
    @Binding var settings: PodcastSettings
    @ViewBuilder let leading: Leading

    var body: some View {
        Section {
            leading
            picker(UltraSourceSettings.transcriptTitle, kind: .transcript)
            picker(UltraSourceSettings.chaptersTitle, kind: .chapters)
        } header: {
            Label(UltraSourceSettings.heading, systemImage: "sparkles")
        } footer: {
            Text(UltraSourceSettings.hint)
        }
    }

    /// One picker. Its rows are tagged as optionals, because its selection is: a bare tag would compile and never select.
    private func picker(_ title: String, kind: UltraSourceKind) -> some View {
        let selected = UltraSourceSettings.podcastBinding($settings, kind: kind)
        return Picker(title, selection: selected) {
            Text(String(localized: "Global Setting")).tag(UltraSource?.none)
            ForEach(UltraSourceSettings.choices(for: kind), id: \.self) { source in
                Text(UltraSourceSettings.title(of: source)).tag(UltraSource?.some(source))
            }
        }
        .accessibilityValue(selected.wrappedValue == nil ? "Global Setting" : (selected.wrappedValue == .ultra ? "ultra.source.ultra" : (selected.wrappedValue == .publisher ? "ultra.source.publisher" : "ultra.source.mine")))
        .accessibilityHint("ultra.podcast.hint")
        .macTooltip("ultra.podcast.hint")
    }
}
