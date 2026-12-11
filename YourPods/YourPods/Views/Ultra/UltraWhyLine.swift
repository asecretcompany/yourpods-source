import SwiftUI

/// A reason the server gave, under a key point, a topic or a chapter claim (web `UltraWhy`): a small "WHY" label over the text.
///
/// The label is stored in sentence case and drawn in capitals, as the web does with CSS. The text is drawn as sent: the server's
/// whys are in the episode's own language, and no translation covers them yet, so this view reads no environment at all. The two
/// texts are one VoiceOver element, so a row's combined element reads the label and then the reason.
struct UltraWhyLine: View {
    let text: String

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(UltraResultsCopy.whyLabel)
                .textCase(.uppercase)
                .font(.caption2.weight(.semibold))
                .foregroundStyle(.secondary)
            Text(text)
                .textSelection(.enabled)
                .font(.subheadline)
                .foregroundStyle(.secondary)
        }
        .accessibilityElement(children: .combine)
    }
}
