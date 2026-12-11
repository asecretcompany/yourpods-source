import SwiftUI

/// The picker that chooses which version of the chapters opens: the one Ultra made, the publisher's or, for a transcript, the listener's own.
///
/// It is drawn by value from the model its owner builds (the players take it from `ChapterCoordinator.sourceSwitch(for:)`, the episode sheet
/// from its tracked inputs), so it holds no store and reads no environment. Its caller decides when to draw it: the model's doc says when
/// that is, two or more versions. Choosing a segment calls `onChoose`, and the owner holds the pick for the session (nothing is written).
struct UltraSourceSwitch: View {
    let model: UltraSourceSwitchModel

    var body: some View {
        Picker(String(localized: "ultra.source.label", defaultValue: "Which version",
                      comment: "Label of the picker that chooses which version of the chapters (or a transcript) opens: the one Ultra made, the publisher's, or the listener's own. Spoken by VoiceOver and shown as the Mac tooltip."),
               selection: Binding(get: { model.selected }, set: { pick in
                   guard pick != model.selected else { return }
                   model.onChoose(pick)
               })) {
            ForEach(model.available, id: \.self) { source in
                Text(Self.title(of: source)).tag(source)
            }
        }
        .pickerStyle(.segmented)
        .accessibilityLabel("ultra.source.label")
        .accessibilityValue(model.selected == .ultra ? "ultra.source.ultra" : (model.selected == .publisher ? "ultra.source.publisher" : "ultra.source.mine"))
        .accessibilityHint("a11y.chapters.source.hint")
        .macTooltip("ultra.source.label")
    }

    /// The words on a segment. "Ultra" is a product name and is not translated.
    private static func title(of source: UltraSource) -> String {
        switch source {
        case .ultra:
            String(localized: "ultra.source.ultra", defaultValue: "Ultra",
                   comment: "Picker option for the version made by Ultra. 'Ultra' is a product name and is not translated.")
        case .publisher:
            String(localized: "ultra.source.publisher", defaultValue: "Publisher",
                   comment: "Picker option for the version supplied by the podcast's publisher, beside Ultra's. The web's 'Publisher'.")
        case .mine:
            String(localized: "ultra.source.mine", defaultValue: "Mine (made on your device)",
                   comment: "Picker option for the version made on the listener's own device, beside Ultra's and the publisher's. It answers the picker's 'Which version' label.")
        }
    }
}
