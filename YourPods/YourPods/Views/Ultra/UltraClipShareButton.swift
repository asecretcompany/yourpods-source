import SwiftUI

/// Share for one moment or topic row: an icon-only button that mints a clip link, or falls back to the episode at the
/// clip's first part. Drawn only while Ultra is on. A Mac sheet window nobody seeded has no store key, so it draws nothing there.
struct UltraClipShareButton: View {
    let run: UltraRun?
    let source: UltraRunSource?
    let episodeLink: String?
    @Environment(\.ultraStore) private var ultraStore
    #if os(iOS)
    @State private var shareAnchor = SharePresentationAnchor()
    #endif

    var body: some View {
        if ultraStore?.isEnabled == true, let run, let source {
            Button {
                #if os(iOS)
                ClipSharePresenter.share(run: run, source: source, episodeLink: episodeLink, from: shareAnchor)
                #else
                ClipSharePresenter.share(run: run, source: source, episodeLink: episodeLink)
                #endif
            } label: {
                Label("Share", systemImage: "square.and.arrow.up")
                    .labelStyle(.iconOnly)
                    .font(.body)
                    .frame(width: 44, height: 44)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            #if os(iOS)
            .background(SharePresentationAnchorView(anchor: shareAnchor).allowsHitTesting(false))
            #endif
            .foregroundStyle(.tint)
            .accessibilityLabel("Share")
            .macTooltip("Share")
        }
    }
}
