import Foundation
import os

/// The pace of Ultra's polling. Pure, so its table runs without a clock.
enum UltraPolling {
    /// The idle tick: web's five-minute cadence.
    static let idleSec = 300
    /// The pace while a request is processing and the server named none. The server's `Retry-After` is always 15.
    static let defaultProcessingSec = 15
    /// The fastest a client polls while a request is processing (web's `pollPace` floor).
    private static let fastestProcessingSec = 5

    /// clamp(retryAfterSec ?? 15, 5...300) while processing; 300 when idle.
    static func nextDelay(retryAfterSec: Int?, isProcessing: Bool) -> Int {
        guard isProcessing else { return idleSec }
        return min(max(retryAfterSec ?? defaultProcessingSec, fastestProcessingSec), idleSec)
    }
}

/// Keeps Ultra's requests and allowance current: ask now, then on the cadence. One cancellable `Task`.
/// The scheduler never starts a sync; it listens for one ending (`PodcastManager.onSyncCompleted`, wired by `YourPodsApp`).
@MainActor
final class UltraRefreshScheduler {
    typealias Sleeper = @Sendable (Duration) async throws -> Void

    private static let logger = Logger(subsystem: "com.yourpods", category: "ultra")

    /// What the scheduler reads: `isEnabled`, `isConnected`, `isRateLimited`, `rateLimitedUntil`, `requests`, `pollAfterSec`.
    /// Set by the owner once the store exists. Weak: the store owns the scheduler.
    weak var store: UltraStore?
    /// What an ask runs. The owner points it at `UltraStore.refresh()`; nil makes every ask a no-op.
    var refresh: (() async -> Void)?

    private(set) var isForeground: Bool = true
    private(set) var isRunning: Bool = false

    /// Test seam: how many times `kick()` has been called, whether or not it then did anything.
    /// `isRunning` is already true after `start()`, so it cannot witness a kick. Never read by production code.
    private(set) var kickCount: Int = 0

    private let sleeper: Sleeper
    private let now: () -> Date
    private var task: Task<Void, Never>?
    /// How many times the cadence has been replaced. A pull that finds it changed after its read leaves the newer cadence alone: a kick
    /// that landed meanwhile has its own read in flight, which re-arming over it would cancel.
    private var armCount = 0

    init(sleep: @escaping Sleeper = { try await Task.sleep(for: $0) }, now: @escaping () -> Date = Date.init) {
        self.sleeper = sleep
        self.now = now
    }

    /// Ultra became enabled: run, and ask at once.
    func start() {
        isRunning = true
        kick()
    }

    /// Ultra became disabled: nothing asks until the next `start()`.
    func stop() {
        isRunning = false
        cancelTask()
    }

    /// Ask now, then continue the cadence from here. One task at a time: the previous wait is cancelled.
    /// Nothing happens unless Ultra is running and the app is in the foreground.
    func kick() {
        kickCount += 1
        guard isRunning, isForeground else {
            Self.logger.debug("⟦ULTRA⟧ kick ignored: running=\(self.isRunning, privacy: .public) foreground=\(self.isForeground, privacy: .public)")
            return
        }
        arm(askFirst: true)
    }

    /// One awaitable ask, for a pull-to-refresh: the same guards as a tick (stopped, background, offline, rate limited, not enabled), then
    /// one store refresh that this call waits for, then the cadence continues from here, waiting first (the read just made is the ask), unless the cadence was replaced meanwhile.
    /// It never awaits the loop's task, which does not end. A guard that fires logs and returns without a read, and leaves the
    /// cadence as it was.
    func refreshNow() async {
        if let reason = reasonNotToAsk() {
            Self.logger.debug("⟦ULTRA⟧ pull skipped: \(reason, privacy: .public)")
            return
        }
        let armed = armCount
        await refresh?()
        guard isRunning, isForeground, armCount == armed else {
            Self.logger.debug("⟦ULTRA⟧ pull finished after the cadence changed (stopped, backgrounded or re-armed by a kick); it is left as it is")
            return
        }
        arm(askFirst: false)
    }

    /// Replaces the loop's task: the previous wait is cancelled. `askFirst` is a kick; without it the loop waits one pace before its
    /// first ask.
    private func arm(askFirst: Bool) {
        armCount += 1
        task?.cancel()
        let sleeper = self.sleeper
        task = Task { [weak self] in
            var ask = askFirst
            while !Task.isCancelled {
                let seconds = ask ? await self?.tick() : self?.delaySeconds()
                ask = true
                guard let seconds else { return }
                do { try await sleeper(.seconds(seconds)) } catch { return }
            }
        }
    }

    /// The app entered or left the foreground: the iOS scene, or the Mac's active state.
    /// Leaving cancels the task at once; entering asks at once, when Ultra is running.
    func setForeground(_ foreground: Bool) {
        isForeground = foreground
        if foreground {
            kick()
        } else {
            cancelTask()
        }
    }

    private func cancelTask() {
        task?.cancel()
        task = nil
    }

    /// One turn of the loop: ask when allowed, then say how long to wait. nil ends the loop.
    private func tick() async -> Int? {
        if let reason = reasonNotToAsk() {
            Self.logger.debug("⟦ULTRA⟧ ask skipped: \(reason, privacy: .public)")
        } else {
            await refresh?()
        }
        guard !Task.isCancelled else { return nil }
        return delaySeconds()
    }

    /// Why this tick must not ask, or nil when it may. The contract's conditions, plus the rate limit.
    private func reasonNotToAsk() -> String? {
        guard isRunning else { return "stopped" }
        guard isForeground else { return "not foreground" }
        guard let store else { return "no store" }
        guard store.isEnabled else { return "not enabled" }
        guard store.isConnected else { return "offline" }
        guard !store.isRateLimited else { return "rate limited" }
        guard !Task.isCancelled else { return "cancelled" }
        return nil
    }

    /// How long to wait after this tick: the pace the store's requests call for, raised to the whole seconds left of a
    /// rate limit (a client polls no faster than the server said). The conversion saturates, so a limit too
    /// long for an `Int` cannot trap.
    private func delaySeconds() -> Int {
        let isProcessing = store?.requests.contains(where: { $0.state == .processing }) ?? false
        let pace = UltraPolling.nextDelay(retryAfterSec: store?.pollAfterSec, isProcessing: isProcessing)
        guard let until = store?.rateLimitedUntil else { return pace }
        let secondsLeft = until.timeIntervalSince(now()).rounded(.up)
        guard secondsLeft > Double(pace) else { return pace }
        return secondsLeft >= Double(Int.max) ? Int.max : Int(secondsLeft)
    }
}
