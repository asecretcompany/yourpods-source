import OSLog
import SwiftUI

/// The banner that tells the listener an Ultra result is ready, an episode could not be processed (unlocked by hand or from a followed podcast), or automatic processing paused (the
/// web's `UltraNotices`). `ContentView` draws one at the root, in a top overlay, so it shows over any tab.
///
/// Dark gate: nothing is drawn unless the store is there, enabled, and has a notice at the head of its queue. The store
/// owns the queue and the notice's 8-second lifetime (an injected sleeper: a `Views/Ultra` file may not call `Task.sleep`),
/// so this view holds only what it shows, and holds the clock back while a sheet covers the root (`covered`: the store's open Ultra
/// sheets, or a modal destination), restarting it when the root is uncovered. There is no animation: it appears and goes at once, which is also what Reduce Motion wants.
///
/// VoiceOver: the sentence is one element (the full text, announced once when its notice becomes the head); Open and Dismiss are
/// sibling `Button`s, so VoiceOver and Full Keyboard Access reach each one. The container is `.contain`, never `.ignore`.
///
/// Open (a ready or failed notice: `UltraNotice.opensThePage`) hands the notice's request to the page through the store (a collapsed notice has none and opens the page alone), goes to Ultra through `NavigationState.go(to:)` (which
/// presents the page modally when the layout hides its tab), then drops the notice.
struct UltraNoticeBanner: View {
    @Environment(\.ultraStore) private var ultraStore
    // Optional, like every Ultra view's managers: a Mac window nobody seeded reads nil instead of trapping.
    @Environment(NavigationState.self) private var navigationState: NavigationState?
    /// The notice whose sentence was last announced, so a redraw of the same head does not announce it again.
    @State private var announcedID: String?

    private static let log = Logger(subsystem: "com.yourpods", category: "ultra")

    var body: some View {
        if let store = ultraStore, store.isEnabled, let head = store.notices.first {
            banner(head, in: store)
        }
    }

    @ViewBuilder
    private func banner(_ head: UltraNotice, in store: UltraStore) -> some View {
        let text = UltraPageCopy.noticeText(head)
        // The banner is an overlay of the root, so a presented sheet sits above it: an episode sheet the store knows is open, a hidden
        // destination shown as a modal, or the full player opened from the mini player (the bar publishes that on the navigation state).
        // The notice is not lost, but its clock must not run unseen, and nothing queues it again. Share and deep-link sheets are not counted.
        let covered = store.hasOpenSheet || navigationState?.modalDestination != nil || navigationState?.isFullPlayerPresented == true
        HStack(spacing: 12) {
            Text(text)
                .font(.subheadline)
                .multilineTextAlignment(.leading)
                .frame(maxWidth: .infinity, alignment: .leading)
                .accessibilityElement(children: .combine)
            if head.opensThePage {
                Button(UltraPageCopy.noticeOpen) { open(head, in: store) }
                    .buttonStyle(.bordered)
                    .accessibilityHint(UltraPageCopy.noticeOpenHint)
            }
            Button { store.dismissNotice() } label: {
                Image(systemName: "xmark")
                    .imageScale(.medium)
                    .padding(6)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.borderless)
            .accessibilityLabel("Dismiss")
            .macTooltip("Dismiss")
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
        .frame(maxWidth: 560)
        .padding(.horizontal, 16)
        .padding(.top, 8)
        .accessibilityElement(children: .contain)
        .task(id: "\(head.id)|\(covered)") {
            if announcedID != head.id {
                announcedID = head.id
                AccessibilityNotification.Announcement(text).post()
            }
            // Covered: no clock. Uncovering restarts this task, which starts a fresh 8 seconds.
            guard !covered else {
                Self.log.debug("⟦ULTRA⟧ notice clock held: the root is covered id=\(head.id, privacy: .public)")
                return
            }
            await store.expireNotice(head)
        }
    }

    /// Open: the request to the page first (a collapsed notice has none and opens the page alone), then Ultra, then the notice goes.
    private func open(_ notice: UltraNotice, in store: UltraStore) {
        guard let navigationState else {
            Self.log.notice("⟦ULTRA⟧ notice Open ignored: no NavigationState in this window")
            return
        }
        if let id = notice.requestIDToOpen { store.requestOpen(id: id) }
        navigationState.go(to: .ultra)
        store.dismissNotice()
        Self.log.notice("⟦ULTRA⟧ notice opened id=\(notice.id, privacy: .public)")
    }
}
