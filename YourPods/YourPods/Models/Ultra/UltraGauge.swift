import Foundation

/// The colour level of the Ultra allowance gauge, ported from `ultraGaugeLevel` in the web's
/// `web/src/utils/ultraGauge.ts`.
nonisolated enum UltraGaugeLevel: Equatable, Sendable {
    /// More than a quarter of the allowance is left: the normal tint.
    case ok
    /// A quarter or less is left: amber.
    case low
    /// A tenth or less is left: red.
    case critical
}

/// The allowance as a share of the period (the sync contract "How a client shows it"), ported from the
/// web's `web/src/utils/ultraGauge.ts`. Pure: no defaults, no store, no UI.
nonisolated enum UltraGauge {
    /// `balance / allowance`, held to `0...1` when finite and `0` when not (the web's `ultraGaugeShare`).
    /// Nil when `allowance` is absent, zero, negative or not a number: with no usable allowance nothing is drawn.
    static func share(balance: Double, allowance: Double?) -> Double? {
        guard let allowance, allowance > 0 else { return nil }
        let share = balance / allowance
        return share.isFinite ? min(max(share, 0), 1) : 0
    }

    /// The share of the credits the account reads, or nil while none are read or when they carry no usable allowance
    /// (the web's `ultraGaugeShare`).
    static func share(_ credits: UltraCredits?) -> Double? {
        share(balance: credits?.balance ?? 0, allowance: credits?.allowance)
    }

    /// The whole percent shown as "N% left": the share rounded, 0 to 100 (the web's `ultraGaugePercent`).
    /// A share outside `0...1`, or one that is not finite, is held to that range first, so `Int(_:)` cannot trap.
    static func percent(_ share: Double) -> Int {
        let held = share.isFinite ? min(max(share, 0), 1) : 0
        return Int((held * 100).rounded())
    }

    /// The colour level, from the unrounded share: red at a tenth or less, amber at a quarter or less (the sync contract;
    /// the web's `ultraGaugeLevel`). 10.4% reads "10% left" in amber, as on the web.
    static func level(_ share: Double) -> UltraGaugeLevel {
        if share <= 0.1 { return .critical }
        if share <= 0.25 { return .low }
        return .ok
    }

    /// The ring's gate: the account has Ultra, the `ultraGauge` switch is on and the credits carry an allowance. Returns the
    /// share to draw, or nil when no ring is drawn (the web's `UltraGaugeRing` gate).
    static func ringShare(isUltra: Bool, gaugeOn: Bool, credits: UltraCredits?) -> Double? {
        isUltra && gaugeOn ? share(credits) : nil
    }
}

/// Where the ring sits: the mini player on an iPhone, the sidebar's bottom bar on an iPad in regular width and on the Mac
/// (the sync contract "persistently in its own chrome"; placement is per client and not on the wire; the web puts the ring in
/// PlayerBar on a phone and in Sidebar elsewhere).
nonisolated enum UltraGaugePlacement: Equatable, Sendable {
    case miniPlayer
    case sidebar

    /// The placement for a navigation presentation: `.compactTabs` is the mini player, `.sidebar` is the sidebar footer.
    static func current(for presentation: NavigationPresentation) -> UltraGaugePlacement {
        switch presentation {
        case .compactTabs: .miniPlayer
        case .sidebar: .sidebar
        }
    }
}

/// What a press on the ring does (the web's `open ? navigate : setOpen(true)`).
nonisolated enum UltraGaugePress: Equatable, Sendable {
    case showPopover
    case openUltra

    /// The first press shows the popover; a press while it shows opens the Ultra page.
    static func next(popoverShown: Bool) -> UltraGaugePress {
        popoverShown ? .openUltra : .showPopover
    }
}
