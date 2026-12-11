import SwiftUI

/// The one predicate that decides whether Ultra exists on this device.
/// `UltraStore.reevaluate()` evaluates it from current
/// state whenever either input changes; every surface reads the result as `ultraStore?.isEnabled` and never re-derives it.
enum UltraEntryPoint {
    /// True when the Ultra account has a client to call (`UltraAccountResolver.ultraAPI()`: the active YourPods profile's, or the
    /// Ultra-only account's) AND the session advisory says Ultra for this account.
    static func isVisible(hasUltraAPI: Bool, ultraAdvisory: Bool) -> Bool { hasUltraAPI && ultraAdvisory }
}

/// The optional environment key that carries the store. A key rather than
/// `@Environment(UltraStore.self)` for the same reason as `GlassAppearanceKey`: a missing
/// `@Observable` environment object TRAPS (`EXC_BREAKPOINT`) the instant a sheet window is built. A missing key reads
/// nil, which draws no Ultra UI. `UltraStore` is `@MainActor`, hence implicitly `Sendable`, so a `static let` default
/// is allowed under Swift 6 language mode.
private struct UltraStoreKey: EnvironmentKey {
    static let defaultValue: UltraStore? = nil
}

extension EnvironmentValues {
    /// The Ultra store, or nil where none was injected. Read it as `@Environment(\.ultraStore)` and draw no Ultra UI when
    /// it is nil; never `@Environment(UltraStore.self)`.
    var ultraStore: UltraStore? {
        get { self[UltraStoreKey.self] }
        set { self[UltraStoreKey.self] = newValue }
    }
}

/// The optional environment key that carries the listener's own ratings, by the same
/// rule as the store's: a missing key reads nil and draws no thumbs.
private struct UltraVotesKey: EnvironmentKey {
    static let defaultValue: UltraVoteBook? = nil
}

extension EnvironmentValues {
    /// The listener's own Ultra ratings, or nil where none was injected (no thumbs are drawn then).
    var ultraVotes: UltraVoteBook? {
        get { self[UltraVotesKey.self] }
        set { self[UltraVotesKey.self] = newValue }
    }
}

/// The optional environment key that carries the run player, by the same rule as the store's: a missing
/// `@Observable` environment object TRAPS in a Mac sheet window, a missing key reads nil and draws no Ultra UI.
/// `UltraRunPlayer` is `@MainActor`, hence implicitly `Sendable`, so a `static let` default is allowed under Swift 6.
private struct UltraRunKey: EnvironmentKey {
    static let defaultValue: UltraRunPlayer? = nil
}

extension EnvironmentValues {
    /// The Ultra run player, or nil where none was injected. Read it as `@Environment(\.ultraRun)` and draw no Ultra UI when it is
    /// nil; never `@Environment(UltraRunPlayer.self)`.
    var ultraRun: UltraRunPlayer? {
        get { self[UltraRunKey.self] }
        set { self[UltraRunKey.self] = newValue }
    }
}

/// The translated Ultra text for the episode on show (the Translate bar), or nil for the originals. A key rather than a parameter or an
/// `@Environment` object because the Ultra views sit several levels below the sheet that holds the model, and a Mac sheet window inherits
/// no observable environment. It is display only: a run, an Up Next clip and a share are always built from the original model.
private struct UltraTextOverlayKey: EnvironmentKey {
    static let defaultValue: UltraTextOverlay? = nil
}

extension EnvironmentValues {
    /// The translated Ultra text, or nil where there is none. A view reads it as `overlay?.x ?? original`.
    var ultraTextOverlay: UltraTextOverlay? {
        get { self[UltraTextOverlayKey.self] }
        set { self[UltraTextOverlayKey.self] = newValue }
    }
}

/// Whether Ultra is on, as a plain flag, for a surface that must not read the store itself (the Now Playing bar, which the wiring
/// guards keep store-free). The view that holds the store seeds it from `ultraStore?.isEnabled`; unseeded it reads false.
private struct UltraSharingEnabledKey: EnvironmentKey {
    static let defaultValue = false
}

extension EnvironmentValues {
    /// True when the store says Ultra is on, false where none was seeded.
    var ultraSharingEnabled: Bool {
        get { self[UltraSharingEnabledKey.self] }
        set { self[UltraSharingEnabledKey.self] = newValue }
    }
}

/// Whether the results on show are a showcase podcast's, read by an account without Ultra: read-only, so the
/// views below draw no clip "+" for them. The episode sheet's results slot seeds it; unseeded it reads false.
private struct UltraShowcaseReadOnlyKey: EnvironmentKey {
    static let defaultValue = false
}

extension EnvironmentValues {
    /// True while the results on show are a showcase podcast's, read by an account without Ultra; false where none was seeded.
    var ultraShowcaseReadOnly: Bool {
        get { self[UltraShowcaseReadOnlyKey.self] }
        set { self[UltraShowcaseReadOnlyKey.self] = newValue }
    }
}
