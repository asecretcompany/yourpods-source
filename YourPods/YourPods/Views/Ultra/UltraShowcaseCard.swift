import SwiftUI

/// The free example card of the episode sheet: what a showcase podcast is, drawn for every account, with a link to the
/// podcast's own page. The sheet builds it from `UltraShowcaseCopy.lines` and decides whether to draw it (the podcast is one of the
/// session's showcase podcasts), so the card holds no store and sends nothing. There is no call to action: nothing here asks the listener
/// to buy anything.
///
/// VoiceOver reads the badge, the heading and the lines as one element, then "About this podcast" as a button of its own with a hint.
/// "About this podcast" is drawn only when the sheet gives the card something to do. System semantic colours only; nothing animates.
struct UltraShowcaseCard: View {
    /// The lines under the heading, in reading order (`UltraShowcaseCopy.lines`).
    let lines: [String]
    /// Opens the podcast's page. Nil draws no button.
    let onAbout: (() -> Void)?

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            VStack(alignment: .leading, spacing: 8) {
                UltraBadge()
                Text(UltraShowcaseCopy.heading)
                    .font(.headline)
                    .fixedSize(horizontal: false, vertical: true)
                ForEach(lines.indices, id: \.self) { index in
                    Text(lines[index])
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
            .accessibilityElement(children: .combine)
            if let onAbout {
                Button(action: onAbout) {
                    Text(UltraShowcaseCopy.about)
                }
                .buttonStyle(.bordered)
                .accessibilityHint(UltraShowcaseCopy.aboutHint)
                .macTooltip(UltraShowcaseCopy.aboutHint)
            }
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(.quaternary, in: .rect(cornerRadius: 12))
        .accessibilityElement(children: .contain)
    }
}
