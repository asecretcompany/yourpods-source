import SwiftUI

/// The public preview's limits as the Ultra page draws them (the web's `UltraLimitsList`): what the preview cannot do,
/// then "Once processed", each a bulleted list whose bullets can carry bullets of their own. Drawn as rows of the page's list: one row
/// per top-level bullet, with its nested bullets indented under it.
///
/// VoiceOver: each sentence is its own element, read in order; the bullet glyphs are hidden (the indent is the nesting); "Once
/// processed" carries the header trait.
struct UltraLimitsList: View {
    var body: some View {
        ForEach(UltraLimits.preview, id: \.text) { bullet in
            UltraLimitBullet(bullet: bullet)
        }
        Text(UltraPageCopy.betaProcessedHeading)
            .font(.subheadline.weight(.semibold))
            .accessibilityAddTraits(.isHeader)
        ForEach(UltraLimits.processed, id: \.text) { bullet in
            UltraLimitBullet(bullet: bullet)
        }
    }
}

/// One top-level bullet and the bullets under it.
private struct UltraLimitBullet: View {
    let bullet: UltraLimits.Bullet

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            line(bullet.text, glyph: "•", indent: 0)
            ForEach(bullet.sub, id: \.self) { sentence in
                line(sentence, glyph: "◦", indent: 20)
            }
        }
    }

    private func line(_ sentence: String, glyph: String, indent: CGFloat) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Text(glyph)
                .accessibilityHidden(true)
            Text(sentence)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(.leading, indent)
    }
}
