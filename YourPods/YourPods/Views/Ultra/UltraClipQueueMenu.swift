import SwiftUI
import os

/// The words the "+" menu speaks. Every body is one `String(localized:)`, so the helper may feed
/// `AccessibilityNotification.Announcement`.
enum UltraClipQueueCopy {
    /// What VoiceOver says after an add. A clip that Play Next moved up is now in Up Next, so it reads like an add; only a
    /// press that changed nothing says the clip was already there.
    static func announcement(for outcome: ClipAddOutcome) -> String {
        switch outcome {
        case .added, .movedToTop:
            String(localized: "queue.clip.added", defaultValue: "Added to Up Next",
                   comment: "Spoken by VoiceOver after the listener adds a clip to the Up Next queue from the add menu on a clip. Spoken, so it must sound complete. 'Up Next' is the queue's screen name.")
        case .alreadyQueued:
            String(localized: "queue.clip.alreadyQueued", defaultValue: "Already in Up Next",
                   comment: "Spoken by VoiceOver when the listener tries to add a clip that is already in the Up Next queue, so nothing changes. Spoken, so it must sound complete. 'Up Next' is the queue's screen name.")
        }
    }
}

/// The "+" of a moment or a topic row: a menu that adds the clip to Up Next, at the tail ("Add to Queue") or at the head
/// ("Play Next"). It shows a checkmark while the clip is in the queue, derived from the queue and never timed.
///
/// Drawn only while the row has a run and a source and the declaration switch is on (the dark-ship gate), and not on a showcase
/// podcast's results read without Ultra (read-only); disabled while the store is off. Both items are
/// also named VoiceOver actions on the control, so a listener can add without opening the menu.
///
/// A third item, Add to Playlist, opens the Add to Playlist sheet for the same run and source the other two queue. It is drawn
/// only while `\.savedListLibrary` holds a library (a Mac sheet window nobody seeded has none), and, being inside the same menu,
/// never on a showcase read without Ultra.
struct UltraClipQueueMenu: View {
    let run: UltraRun?
    let source: UltraRunSource?
    @Environment(PlayerManager.self) private var playerManager
    @Environment(\.ultraShowcaseReadOnly) private var showcaseReadOnly
    @Environment(\.savedListLibrary) private var savedListLibrary
    @State private var savedListSheet: SavedListSheetItem?

    private static let log = Logger(subsystem: "com.yourpods", category: "ultra")

    var body: some View {
        if let run, let source, playerManager.clipDeclarationSwitch(), !showcaseReadOnly {
            let queued = playerManager.queue.contains { $0.id == run.clipId }
            Menu {
                Button { add(run, source, playNext: false) } label: {
                    Label("Add to Queue", systemImage: "text.append")
                }
                Button { add(run, source, playNext: true) } label: {
                    Label("Play Next", systemImage: "text.insert")
                }
                if savedListLibrary != nil {
                    Button { addToPlaylist(run, source) } label: {
                        Label("Add to Playlist…", systemImage: "text.badge.plus")
                    }
                }
            } label: {
                Image(systemName: queued ? "checkmark.circle" : "plus.circle")
                    .font(.body)
                    .frame(width: 44, height: 44)
                    .contentShape(Rectangle())
            }
            .pullDownOnMac()
            .foregroundStyle(.tint)
            .accessibilityLabel("queue.clip.addMenu")
            .accessibilityValue(queued ? "queue.clip.queuedValue" : "")
            .accessibilityAction(named: "Add to Queue") { add(run, source, playNext: false) }
            .accessibilityAction(named: "Play Next") { add(run, source, playNext: true) }
            .accessibilityActions {
                if savedListLibrary != nil {
                    Button("Add to Playlist") { addToPlaylist(run, source) }
                }
            }
            .macTooltip("queue.clip.addMenu")
            .disabled(!playerManager.canQueueClips)
            .sheet(item: $savedListSheet) { item in
                AddToSavedListSheet(draft: item.draft)
                    // macOS sheets are separate windows and inherit no custom key: see AppEnvironmentModifier.swift.
                    .environment(\.savedListLibrary, savedListLibrary)
            }
        }
    }

    private func add(_ run: UltraRun, _ source: UltraRunSource, playNext: Bool) {
        // A VoiceOver action on a disabled control may still reach this handler.
        guard playerManager.canQueueClips else {
            Self.log.notice("⟦CLIPROW⟧ add ignored: the clip menu is disabled for \(run.clipId, privacy: .public)")
            return
        }
        Task { @MainActor in
            do {
                let outcome = try await playerManager.addClipToUpNext(run, source: source, playNext: playNext)
                AccessibilityNotification.Announcement(UltraClipQueueCopy.announcement(for: outcome)).post()
            } catch {
                Self.log.error("Clip queue command failed: \(String(describing: error), privacy: .public)")
            }
        }
    }

    /// Opens the Add to Playlist sheet for the clip: the draft is built from the run and source the menu queues.
    private func addToPlaylist(_ run: UltraRun, _ source: UltraRunSource) {
        // A VoiceOver action on a disabled control may still reach this handler, as for `add`.
        guard playerManager.canQueueClips else {
            Self.log.notice("⟦CLIPROW⟧ add to playlist ignored: the clip menu is disabled for \(run.clipId, privacy: .public)")
            return
        }
        savedListSheet = SavedListSheetItem(draft: SavedListItemDraft.clip(run, source: source))
    }
}
