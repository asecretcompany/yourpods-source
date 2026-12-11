import SwiftUI

/// The chip on a library podcast's page that says whether Ultra processes its new episodes: "Ultra: auto", "Ultra: off"
/// or "Ultra: paused", in words, never by colour alone. A press opens the podcast's settings, where the switch is. It draws nothing
/// unless the store is enabled and the podcast is in the library. The store is read through the optional key; the call site also gates
/// on both, so a browsed podcast gets no empty row. Reading the state is free of requests except one `loadFeed(fresh: false)`, which
/// the store answers from what it holds or asks for once.
struct UltraAutoChip: View {
    let feedUrl: String
    let onOpen: () -> Void

    @Environment(\.ultraStore) private var ultraStore

    var body: some View {
        if let store = ultraStore, store.isEnabled, store.isInLibrary(feedUrl: feedUrl) {
            let state = UltraFollowMath.autoState(follow: store.follow(feedUrl: feedUrl))
            Button(action: onOpen) {
                Text(UltraPageCopy.chipLabel(state))
                    .font(.caption.weight(.semibold))
                    .padding(.horizontal, 10)
                    .padding(.vertical, 4)
                    .background(.quaternary, in: Capsule())
            }
            .buttonStyle(.plain)
            .frame(maxWidth: .infinity, alignment: .leading)
            .accessibilityLabel(UltraPageCopy.chipLabel(state))
            .accessibilityHint(UltraPageCopy.chipHint)
            .macTooltip(UltraPageCopy.chipHint)
            // Keyed on the store's answer too, so in Ultra-only mode a read withheld until the lists landed runs once they name the
            // podcast. With the mode absent the answer is always true.
            .task(id: "\(feedUrl)|\(store.mayLookUpFeed(feedUrl: feedUrl))") { await store.loadFeed(feedUrl: feedUrl, fresh: false) }
        }
    }
}
