import SwiftUI

/// The optional environment key that carries the saved lists ("Playlists"). A key rather than
/// `@Environment(SavedListLibrary.self)` for the same reason as `\.ultraStore`: a missing `@Observable` environment object TRAPS
/// (`EXC_BREAKPOINT`) the instant a Mac sheet window is built, and a Mac sheet window inherits no environment. A missing key reads
/// nil, which draws no lists. `SavedListLibrary` is `@MainActor`, hence implicitly `Sendable`, so a `static let` default is allowed
/// under Swift 6 language mode.
///
/// The screens reach the sync engine through `PlayerManager.savedListEngine`, not through a key of its own.
private struct SavedListLibraryKey: EnvironmentKey {
    static let defaultValue: SavedListLibrary? = nil
}

extension EnvironmentValues {
    /// The saved lists, or nil where none was injected (no lists are drawn then). Read it as `@Environment(\.savedListLibrary)`;
    /// never `@Environment(SavedListLibrary.self)`.
    var savedListLibrary: SavedListLibrary? {
        get { self[SavedListLibraryKey.self] }
        set { self[SavedListLibraryKey.self] = newValue }
    }
}
