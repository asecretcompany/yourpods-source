import Foundation
import os

/// Manages a countdown sleep timer that pauses playback when it expires.
@MainActor
@Observable
final class SleepTimerManager {
    private let logger = Logger(subsystem: "com.yourpods", category: "SleepTimerManager")
    
    /// Whether the timer is currently running.
    var isActive: Bool = false
    
    /// Remaining seconds on the timer.
    var remainingSeconds: Int = 0
    
    /// The originally selected duration in minutes.
    var selectedMinutes: Int = 0
    
    /// When true, playback will stop at the end of the current episode
    /// instead of auto-advancing to the next one.
    var stopAfterCurrentEpisode: Bool = false

    /// True only while a timer was started by the automatic sleep policy.
    private(set) var isAutomaticallyArmed = false
    
    /// Preset durations offered to the user.
    static let presets: [Int] = [5, 15, 30, 60]
    
    /// Callback to pause playback when the timer expires.
    var onTimerExpired: (() -> Void)?

    /// Called only for an explicit listener cancellation, never for expiry or replacement.
    var onUserCancel: (() -> Void)?

    /// Whether playback is playing or meant to be (loading, stalled, an Ultra jump), read once per tick. The app wires it to
    /// `PlayerManager.isMeantToPlay`; the default keeps a timer with no source pausing at its deadline as before.
    @ObservationIgnored var isMeantToPlay: @MainActor () -> Bool = { true }

    /// What the last tick (or the start) saw of `isMeantToPlay`, and when. The deadline is wall-clock time and keeps running
    /// while iOS suspends a paused app; when the listener resumes, the overdue tick finds the deadline long passed. Only an
    /// overdue tick (`overdueAfter` past the deadline, or after a gap since the last tick that only a suspension makes)
    /// whose last tick saw playback paused ends the timer without pausing the play just started. An on-time deadline
    /// always pauses, even right after a brief pause and resume.
    @ObservationIgnored private var lastTickSawPlayback = true
    @ObservationIgnored private var lastTickAt: Date?
    static let overdueAfter: TimeInterval = 5
    
    // Concurrency-safety: written only by start()/stop(), which are main-actor. The deinit reads it
    // after the last reference is gone, so nothing can touch it concurrently; Timer isn't Sendable,
    // which is the only reason that read is rejected.
    @ObservationIgnored private nonisolated(unsafe) var timer: Timer?

    /// When the countdown ends. The tick reads it, so a late, coalesced or missed tick (a scroll holds the
    /// run loop in tracking mode) never stretches the timer.
    @ObservationIgnored private var deadline: Date?

    /// The clock the countdown reads. Tests pass a frozen one.
    @ObservationIgnored private let now: @MainActor () -> Date

    init(now: @escaping @MainActor () -> Date = { Date() }) {
        self.now = now
    }
    
    // MARK: - Controls
    
    /// Start a countdown for the given number of minutes.
    func start(minutes: Int) {
        start(minutes: minutes, automatically: false)
    }

    func startAutomatically(minutes: Int) {
        start(minutes: minutes, automatically: true)
    }

    private func start(minutes: Int, automatically: Bool) {
        stop()
        isAutomaticallyArmed = automatically
        selectedMinutes = minutes
        remainingSeconds = minutes * 60
        deadline = now().addingTimeInterval(TimeInterval(minutes * 60))
        lastTickSawPlayback = isMeantToPlay()
        lastTickAt = now()
        isActive = true
        
        logger.info("Sleep timer started: \(minutes) minutes")
        
        let timer = Timer(timeInterval: 1.0, repeats: true) { [weak self] _ in
            // The run loop that fires this is main (start() is main-actor code), so
            // performOnMainActor runs the tick synchronously: the timing is unchanged.
            guard let self else { return }
            performOnMainActor { self.tick() }
        }
        // `.common`, not the default mode only: ticks keep coming while a list scrolls.
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer
    }
    
    /// Reads the time left to the deadline: called by the timer each second, and directly by tests.
    func tick() {
        guard isActive, let deadline else { return }
        let tickAt = now()
        let sawPlaybackBefore = lastTickSawPlayback
        let previousTickAt = lastTickAt ?? tickAt
        lastTickSawPlayback = isMeantToPlay()
        lastTickAt = tickAt
        let left = Int(deadline.timeIntervalSince(tickAt).rounded(.up))
        if left <= 0 {
            let overdue = tickAt.timeIntervalSince(deadline) > Self.overdueAfter
                || tickAt.timeIntervalSince(previousTickAt) > Self.overdueAfter
            if sawPlaybackBefore || !overdue {
                logger.info("Sleep timer expired — pausing playback")
                onTimerExpired?()
            } else {
                logger.info("Sleep timer expired while playback was paused — ending it without a pause")
            }
            stop()
        } else if left != remainingSeconds {
            remainingSeconds = left
        }
    }
    
    /// Stop and reset the timer (including end-of-episode mode).
    func stop() {
        timer?.invalidate()
        timer = nil
        deadline = nil
        isActive = false
        remainingSeconds = 0
        selectedMinutes = 0
        stopAfterCurrentEpisode = false
        isAutomaticallyArmed = false
    }

    /// Cancel the current timer because the listener explicitly asked to cancel it.
    func cancelByUser() {
        guard isActive || stopAfterCurrentEpisode else { return }
        onUserCancel?()
        stop()
    }
    
    /// Extend the active timer by additional minutes.
    func extend(minutes: Int) {
        guard isActive else { return }
        remainingSeconds += minutes * 60
        deadline = deadline?.addingTimeInterval(TimeInterval(minutes * 60))
        selectedMinutes += minutes
        logger.info("Sleep timer extended by \(minutes) minutes, \(self.remainingSeconds)s remaining")
    }
    
    /// Activate "DriftOff Mode" — playback stops when the current episode finishes.
    func startEndOfEpisode() {
        startEndOfEpisode(automatically: false)
    }

    func startAutomaticallyEndOfEpisode() {
        startEndOfEpisode(automatically: true)
    }

    private func startEndOfEpisode(automatically: Bool) {
        stop() // Cancel any running countdown timer
        stopAfterCurrentEpisode = true
        isAutomaticallyArmed = automatically
        logger.info("Sleep timer: DriftOff Mode activated")
    }
    
    /// Cancel "DriftOff Mode".
    func cancelEndOfEpisode() {
        stopAfterCurrentEpisode = false
        isAutomaticallyArmed = false
        logger.info("Sleep timer: DriftOff Mode cancelled")
    }
    
    /// Formatted remaining time string (e.g. "14:32").
    ///
    /// A countdown, not a clock: minutes never roll over to hours, so a timer
    /// extended past an hour reads "61:01", not "1:01:01". See
    /// `DurationFormatting.countdown(_:)`.
    var formattedRemaining: String {
        DurationFormatting.countdown(remainingSeconds)
    }
    
    deinit {
        timer?.invalidate()
    }
}
