import SwiftUI

/// The pill's text colour as plain numbers, so a test can compute its contrast.
enum UltraMarkTint {
    typealias RGB = (r: Double, g: Double, b: Double)
    /// A deep teal (#005966) for light mode: 6.4:1 on its own 14% tint over white, 5.8:1 over the grouped-list gray. The system teal
    /// measured about 2.3:1 there.
    static let light: RGB = (r: 0, g: 89 / 255, b: 102 / 255)
    /// The system teal's dark value (#40C8E0): 8.8:1 on its tint over black, 6.5:1 over the elevated gray.
    static let dark: RGB = (r: 0x40 / 255, g: 0xC8 / 255, b: 0xE0 / 255)

    static func color(for scheme: ColorScheme) -> Color {
        let c = scheme == .dark ? dark : light
        return Color(red: c.r, green: c.g, blue: c.b)
    }
}

/// The pill an episode or Up Next row wears when Ultra has unlocked the episode ("Ultra ✓") or is processing it (the stage word).
/// Text only, in the style of the row's "Queued" pill: the state is a word, never a colour or a glyph alone. It is told its state and
/// never asks a store, because the parent list computes the mark once per body (`UltraStore.mark(for:)`).
///
/// A pill renders whole or not at all, so it is `fixedSize`; the rows that draw it offer a candidate without it for a narrow width.
struct UltraMark: View {
    let state: UltraMarkState

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.colorSchemeContrast) private var contrast

    var body: some View {
        let tint = UltraMarkTint.color(for: colorScheme)
        Text(Self.text(state))
            .font(.system(size: 9, weight: .bold))
            .padding(.horizontal, 5)
            .padding(.vertical, 1)
            .background(tint.opacity(0.14))
            .foregroundStyle(ContrastPreference.chipText(tint, contrast: contrast))
            .clipShape(RoundedRectangle(cornerRadius: 3))
            .fixedSize()
            .accessibilityLabel(Self.spoken(state))
    }

    /// The words on the pill.
    static func text(_ state: UltraMarkState) -> LocalizedStringResource {
        switch state {
        case .ready:
            LocalizedStringResource("ultra.mark.ready", defaultValue: "Ultra \u{2713}",
                                    comment: "Small pill on an episode or Up Next row: Ultra has processed this episode, so its transcript, chapters and summary are unlocked. 'Ultra' is the product name and is never translated; the tick stays. Keep it as short as it is, the pill does not grow.")
        case .working(let stage):
            LocalizedStringResource("ultra.mark.working", defaultValue: "Ultra: \(String(localized: UltraReasonCopy.stageWord(for: stage)))",
                                    comment: "Small pill on an episode or Up Next row while Ultra is processing the episode. The argument is the stage word, such as 'Transcribing' or 'Queued', already translated. 'Ultra' is the product name and is never translated. Keep the product name first, so the pill is never mistaken for the 'Queued' pill of the Up Next queue.")
        }
    }

    /// What VoiceOver adds to an episode or Up Next row's label. The rows take it as a plain string (`EpisodeAccessibility` is compiled
    /// into the Watch app, which has no Ultra types).
    static func spoken(_ state: UltraMarkState) -> String {
        switch state {
        case .ready:
            String(localized: "ultra.mark.readyLabel", defaultValue: "Unlocked with Ultra",
                   comment: "Spoken by VoiceOver on an episode or Up Next row that Ultra has processed, after the row's other details. Not drawn; the pill reads 'Ultra ✓'. 'Ultra' is the product name and is never translated.")
        case .working(let stage):
            String(localized: "ultra.mark.workingLabel",
                   defaultValue: "Ultra is working on this episode: \(String(localized: UltraReasonCopy.stageWord(for: stage)))",
                   comment: "Spoken by VoiceOver on an episode or Up Next row that Ultra is processing, after the row's other details. Not drawn. The argument is the stage word, such as 'Transcribing' or 'Queued', already translated. 'Ultra' is the product name and is never translated.")
        }
    }
}
