import Foundation

/// Decides whether an automatic sleep timer can arm from the current playback and settings state.
struct AutoSleepPolicy {
    let isEnabled: Bool
    let window: AutoSleepWindow?
    let calendar: Calendar

    struct CancelHold {
        let window: AutoSleepWindow
        let expiresAt: Date
    }

    func shouldArm(
        at date: Date,
        isPlaying: Bool,
        isTimerRunning: Bool,
        isCarPlayConnected: Bool,
        cancelHold: CancelHold?
    ) -> Bool {
        isEnabled && isPlaying && !isTimerRunning && !isCarPlayConnected
            && activeCancelHold(cancelHold, at: date) == nil
            && window?.contains(date, calendar: calendar) == true
    }

    /// Records a listener's cancellation inside the enabled window until the next opening.
    func cancelHold(at date: Date) -> CancelHold? {
        guard isEnabled, let window, window.contains(date, calendar: calendar),
              let nextOpening = window.nextOpening(after: date, calendar: calendar) else {
            return nil
        }
        return CancelHold(window: window, expiresAt: nextOpening)
    }

    /// Recheck a stored hold after a clock or settings change and discard it if this returns nil.
    func activeCancelHold(_ hold: CancelHold?, at date: Date) -> CancelHold? {
        guard isEnabled, let hold, hold.window == window, date < hold.expiresAt else { return nil }
        return hold
    }
}
