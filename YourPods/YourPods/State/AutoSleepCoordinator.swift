import Foundation
import Observation
import os

/// One automatic timer policy for every playback surface on this device.
@MainActor
final class AutoSleepCoordinator {
    private struct CancelRecord: Codable {
        let startMinute: Int
        let endMinute: Int
        let expiresAt: Date
    }

    private static let cancelKey = "sleepTimerAutoCancelHold"
    private let logger = Logger(subsystem: "com.yourpods", category: "SleepTimerManager")

    private let settings: SettingsManager
    private let isPlaying: @MainActor () -> Bool
    private weak var sleepTimer: SleepTimerManager?
    private let isCarPlayConnected: @MainActor () -> Bool
    private let now: @MainActor () -> Date
    private let calendar: @MainActor () -> Calendar
    private let defaults: UserDefaults
    private var cancelRecord: CancelRecord?
    /// The one scheduled re-check: the next window opening while playing with no timer, or the closing of the window an
    /// automatic End of episode was armed in. Read by tests, which fire it instead of waiting.
    private(set) var wakeUpTimer: Timer?
    private var timeZoneObserver: NSObjectProtocol?
    private var isObserving = false

    init(settings: SettingsManager, sleepTimer: SleepTimerManager,
         defaults: UserDefaults = .standard,
         isPlaying: @escaping @MainActor () -> Bool,
         isCarPlayConnected: @escaping @MainActor () -> Bool = { false },
         now: @escaping @MainActor () -> Date = { Date() },
         calendar: @escaping @MainActor () -> Calendar = { .autoupdatingCurrent }) {
        self.settings = settings
        self.isPlaying = isPlaying
        self.sleepTimer = sleepTimer
        self.defaults = defaults
        self.isCarPlayConnected = isCarPlayConnected
        self.now = now
        self.calendar = calendar
    }

    isolated deinit {
        wakeUpTimer?.invalidate()
        if let timeZoneObserver { NotificationCenter.default.removeObserver(timeZoneObserver) }
    }

    func startObserving() {
        guard !isObserving else { return }
        isObserving = true
        if let data = defaults.data(forKey: Self.cancelKey) {
            cancelRecord = try? JSONDecoder().decode(CancelRecord.self, from: data)
        }
        sleepTimer?.onUserCancel = { [weak self] in self?.recordUserCancel() }
        timeZoneObserver = NotificationCenter.default.addObserver(
            forName: .NSSystemTimeZoneDidChange, object: nil, queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in self?.applicationDidBecomeActive() }
        }
        observeInputs()
    }

    func applicationDidBecomeActive() {
        guard isObserving else { return }
        evaluate(isPlaying: isPlaying())
    }

    func carPlayDidConnect() {
        if sleepTimer?.isAutomaticallyArmed == true { sleepTimer?.stop() }
        applicationDidBecomeActive()
    }

    func carPlayDidDisconnect() { applicationDidBecomeActive() }

    private func observeInputs() {
        let playing = withObservationTracking {
            _ = settings.sleepTimerAutoEnabled
            _ = settings.sleepTimerAutoStartMinute
            _ = settings.sleepTimerAutoEndMinute
            _ = settings.sleepTimerAutoMinutes
            _ = settings.sleepTimerAutoMode
            _ = sleepTimer?.isActive
            _ = sleepTimer?.stopAfterCurrentEpisode
            return isPlaying()
        } onChange: { [weak self] in
            Task { @MainActor [weak self] in self?.observeInputs() }
        }
        evaluate(isPlaying: playing)
    }

    private func evaluate(isPlaying: Bool) {
        wakeUpTimer?.invalidate()
        wakeUpTimer = nil
        guard let sleepTimer else { return }

        let date = now()
        let policy = policy()
        // An End of episode this coordinator armed belongs to the window it was armed in. Once auto is off, the window has
        // closed, or playback resumes outside it, it is withdrawn, as CarPlay withdraws one (spec rule 8): not a listener's
        // cancel, so no hold. Without this it outlived the night and stopped the next morning's auto-advance. A countdown
        // ends at its own deadline, and a timer the listener set is never touched.
        let closing = policy.isEnabled ? policy.window?.closing(containing: date, calendar: policy.calendar) : nil
        if sleepTimer.isAutomaticallyArmed, sleepTimer.stopAfterCurrentEpisode, closing == nil {
            logger.info("Automatic End of episode withdrawn: auto is off or the window is closed")
            sleepTimer.stop()
        }
        let hold = activeCancelHold(policy: policy, at: date)
        let isCarPlayConnected = isCarPlayConnected()
        let isTimerRunning = sleepTimer.isActive || sleepTimer.stopAfterCurrentEpisode
        if policy.shouldArm(at: date, isPlaying: isPlaying, isTimerRunning: isTimerRunning,
                            isCarPlayConnected: isCarPlayConnected, cancelHold: hold) {
            switch settings.sleepTimerAutoMode {
            case .minutes: sleepTimer.startAutomatically(minutes: settings.sleepTimerAutoMinutes)
            case .endOfEpisode: sleepTimer.startAutomaticallyEndOfEpisode()
            }
        } else if isPlaying && policy.isEnabled && !isTimerRunning && !isCarPlayConnected,
                  let next = hold?.expiresAt ?? policy.window?.nextOpening(after: date, calendar: policy.calendar) {
            scheduleWakeUp(at: next, from: date)
        }
        // Playback can run straight through the closing with no input changing: one wake-up there withdraws it.
        if sleepTimer.isAutomaticallyArmed, sleepTimer.stopAfterCurrentEpisode, let closing {
            scheduleWakeUp(at: closing, from: date)
        }
    }

    private func scheduleWakeUp(at fireDate: Date, from date: Date) {
        let timer = Timer(timeInterval: max(0.05, fireDate.timeIntervalSince(date)), repeats: false) { [weak self] _ in
            Task { @MainActor [weak self] in self?.applicationDidBecomeActive() }
        }
        RunLoop.main.add(timer, forMode: .common)
        wakeUpTimer = timer
    }

    private func policy() -> AutoSleepPolicy {
        AutoSleepPolicy(
            isEnabled: settings.sleepTimerAutoEnabled,
            window: AutoSleepWindow(startMinute: settings.sleepTimerAutoStartMinute,
                                    endMinute: settings.sleepTimerAutoEndMinute),
            calendar: calendar()
        )
    }

    private func recordUserCancel() {
        guard let hold = policy().cancelHold(at: now()) else { return }
        let record = CancelRecord(startMinute: settings.sleepTimerAutoStartMinute,
                                  endMinute: settings.sleepTimerAutoEndMinute,
                                  expiresAt: hold.expiresAt)
        cancelRecord = record
        if let data = try? JSONEncoder().encode(record) { defaults.set(data, forKey: Self.cancelKey) }
    }

    private func activeCancelHold(policy: AutoSleepPolicy, at date: Date) -> AutoSleepPolicy.CancelHold? {
        guard let cancelRecord else { return nil }
        if let window = AutoSleepWindow(startMinute: cancelRecord.startMinute, endMinute: cancelRecord.endMinute) {
            let hold = AutoSleepPolicy.CancelHold(window: window, expiresAt: cancelRecord.expiresAt)
            if let active = policy.activeCancelHold(hold, at: date) { return active }
        }
        self.cancelRecord = nil
        defaults.removeObject(forKey: Self.cancelKey)
        return nil
    }
}
