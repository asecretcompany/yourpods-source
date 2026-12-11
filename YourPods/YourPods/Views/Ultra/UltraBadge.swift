import SwiftUI

/// The ULTRA badge beside "YourPods Pro" on the account header (plan 4, task 11): a capsule with a sparkle and the capitals. The capitals
/// are a mark, not a sentence, so they are not in the catalog; VoiceOver and the Mac tooltip say the product's name instead of spelling
/// them. Not the gate: `AccountHeaderTitle` draws it only when the resolved header says the account has Ultra. System semantic colours
/// only (primary text on a faint fill), so it reads in light, dark and increased contrast.
struct UltraBadge: View {
    var body: some View {
        HStack(spacing: 3) {
            Image(systemName: "sparkles")
                .accessibilityHidden(true)
            Text(verbatim: "ULTRA")
        }
        .font(.caption2.weight(.bold))
        .foregroundStyle(.primary)
        .padding(.horizontal, 7)
        .padding(.vertical, 2)
        .background(Capsule().fill(Color.secondary.opacity(0.2)))
        .fixedSize()
        .macTooltip(UltraPageCopy.name)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(UltraPageCopy.name)
    }
}

/// An account header's title with the ULTRA badge beside it when the resolved header has one. Both account headers (Settings' section
/// header and the phone home's summary) draw their title through this, so the badge is drawn in one place and the title and badge read
/// as one VoiceOver element: "YourPods Pro, YourPods Ultra".
struct AccountHeaderTitle: View {
    let header: SettingsAccountHeader.Resolved

    init(_ header: SettingsAccountHeader.Resolved) {
        self.header = header
    }

    var body: some View {
        HStack(spacing: 6) {
            Text(header.title)
            if header.showsUltraBadge {
                UltraBadge()
            }
        }
        .accessibilityElement(children: .combine)
    }
}
