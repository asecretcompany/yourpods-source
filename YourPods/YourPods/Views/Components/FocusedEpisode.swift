import SwiftUI

extension FocusedValues {
    /// The episode the Mac's Episode menu acts on: the row or open detail sheet that has keyboard
    /// focus, or, with nothing focused, the mini player's current episode (SP-M).
    @Entry var focusedEpisode: Episode?
}

/// Only a snapshot-backed detail sheet supplies these closures. Presence blocks
/// fallback to its transient Episode, including while its actions are unavailable.
@MainActor
struct SnapshotEpisodeActions {
    enum Action { case playNext, addToQueue, markPlayed }
    let canPerform: @MainActor () -> Bool
    let playNext: @MainActor () -> Void
    let addToQueue: @MainActor () -> Void
    let markPlayed: @MainActor () -> Void
    var isAvailable: Bool { canPerform() }

    static func route(_ action: Action, snapshot: SnapshotEpisodeActions?, managed: () -> Void) {
        guard let snapshot else { managed(); return }
        guard snapshot.isAvailable else { return }
        switch action {
        case .playNext: snapshot.playNext()
        case .addToQueue: snapshot.addToQueue()
        case .markPlayed: snapshot.markPlayed()
        }
    }
}

extension FocusedValues {
    @Entry var snapshotEpisodeActions: SnapshotEpisodeActions?
}

/// The Episode menu's Unlock with Ultra: the unlock card's own press, published only while the card would act (plan 4 task 12).
@MainActor
struct UltraMenuCommand {
    let perform: @MainActor () -> Void
}

/// The Controls menu's Stop Moment / Stop Topic: ends the run that owns the player. `kind` names the item.
@MainActor
struct UltraStopCommand: Equatable {
    let kind: UltraRun.Kind
    let perform: @MainActor () -> Void

    /// Equal by `kind` alone: `perform` always stops the same run player, and the mini player's 2 Hz body passes would otherwise
    /// publish a new value each time.
    nonisolated static func == (lhs: UltraStopCommand, rhs: UltraStopCommand) -> Bool { lhs.kind == rhs.kind }
}

extension FocusedValues {
    /// Whether the Ultra menu items exist: the store's flag, published by the root. `MacCommands` cannot read the store (a `Commands`
    /// body does not see a window's custom environment keys), so the flag, the card's press and the run's stop all travel as focused
    /// values.
    @Entry var ultraMenuEnabled: Bool?
    @Entry var ultraUnlockCommand: UltraMenuCommand?
    @Entry var ultraStopCommand: UltraStopCommand?
}
