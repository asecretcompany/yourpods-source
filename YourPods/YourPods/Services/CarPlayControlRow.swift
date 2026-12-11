import Foundation

/// Which controls CarPlay draws, and what the rate button does next.
///
/// Pure by necessity, not by taste. **CarPlay cannot be exercised on the
/// Simulator** (`CarPlayLocalizationGuardTests:41-43`), so behaviour that is not
/// expressible as a function over values has no evidence behind it until it
/// reaches a real car. Everything decidable lives here; `CarPlayService` only
/// renders the answer.
enum CarPlayControlRow {

    /// The app's one speed ladder. Not a second copy — the phone speed grid,
    /// the settings pickers and the remote command centre all read this array.
    @MainActor
    static var ladder: [Float] { AudioManager.availableRates }

    /// Split a stored layout into the row and the more-sheet.
    ///
    /// Unknown types are skipped rather than dropped: `LayoutItem` still stores,
    /// orders and re-emits them, so a control added by a future build survives a
    /// round-trip through this one. They are simply never offered here, because
    /// a button this build cannot draw is worse than no button.
    static func resolve(_ layout: [LayoutItem]) -> (visible: [CarPlayControlType], overflow: [CarPlayControlType]) {
        let known = layout.compactMap { item -> (CarPlayControlType, Bool)? in
            guard let type = CarPlayControlType(rawValue: item.type) else { return nil }
            return (type, item.visible)
        }

        let visible = known.filter(\.1).map(\.0).prefix(CarPlayControlType.maxVisible)
        let shown = Set(visible)

        // Catalogue order, not stored order: the sheet is a stable reference
        // list, and a user who reorders the row should not see the sheet
        // reshuffle underneath them.
        let overflow = CarPlayControlType.allCases.filter { !shown.contains($0) }

        return (Array(visible), overflow)
    }

    /// The next rate one tap forward, wrapping at the top.
    ///
    /// A stored per-podcast speed is a free `Float` and need not be on the
    /// ladder, so snap to the nearest rung before advancing — the same
    /// nearest-index rule `CarPlayService.nearestRateIndex(for:)` already uses
    /// for the −/+ pair this button replaces.
    @MainActor
    static func nextRate(after current: Float, in rates: [Float]? = nil) -> Float {
        let rates = rates ?? ladder
        guard !rates.isEmpty else { return current }
        let index = rates.enumerated()
            .min(by: { abs($0.element - current) < abs($1.element - current) })?.offset ?? 0
        return rates[(index + 1) % rates.count]
    }
}
