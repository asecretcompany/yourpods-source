import Foundation

/// The device-local record behind the "Get started" card. It lives in `UserDefaults` behind `SettingsManager.getStarted`
/// and never syncs: no key of it is in `asProfilePayload()`.
struct GetStartedRecord: Equatable, Sendable {
    /// `unknown` until the card is first decided; `hidden` is final until "Show Getting Started" reopens it.
    enum Status: String, Sendable { case unknown, active, hidden }

    var status: Status = .unknown
    var handTicks: Set<GetStartedStepID> = []
    var sawExample = false
    var sawEverywhere = false

    /// Only `unknown` → `active`, and only once onboarding is done. `hidden` and `active` are left as they are.
    func activatedIfEligible(hasCompletedOnboarding: Bool) -> GetStartedRecord {
        guard status == .unknown, hasCompletedOnboarding else { return self }
        var next = self
        next.status = .active
        return next
    }

    /// The listener closed the card.
    func hidden() -> GetStartedRecord {
        var next = self
        next.status = .hidden
        return next
    }

    /// "Show Getting Started": active again, with every device mark (hand ticks, saw-example, saw-everywhere) cleared.
    func reopened() -> GetStartedRecord {
        GetStartedRecord(status: .active, handTicks: [], sawExample: false, sawEverywhere: false)
    }

    /// Ticks or un-ticks a step by hand. A no-op for a step the facts already finish: its circle is not a button.
    func togglingHandTick(_ id: GetStartedStepID, isDoneByFact: Bool) -> GetStartedRecord {
        guard !isDoneByFact else { return self }
        var next = self
        if next.handTicks.contains(id) { next.handTicks.remove(id) } else { next.handTicks.insert(id) }
        return next
    }
}
