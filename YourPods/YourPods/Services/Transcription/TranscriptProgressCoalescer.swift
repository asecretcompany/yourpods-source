import Synchronization

/// Leading-edge throttling: pass the first reading, then at most one per interval unless the phase changes.
final class TranscriptProgressCoalescer: Sendable {
    static let iOSInterval: Duration = .milliseconds(250)

    private let last = Mutex<(phase: TranscriptGenerationProgress.Phase, instant: ContinuousClock.Instant)?>(nil)
    private let interval: Duration
    private let now: @Sendable () -> ContinuousClock.Instant

    init(interval: Duration, now: @escaping @Sendable () -> ContinuousClock.Instant = { .now }) {
        self.interval = interval
        self.now = now
    }

    func admits(_ progress: TranscriptGenerationProgress) -> Bool {
        last.withLock { last in
            let instant = now()
            if let last, last.phase == progress.phase, last.instant.duration(to: instant) < interval {
                return false
            }
            last = (progress.phase, instant)
            return true
        }
    }

    func reset() {
        last.withLock { $0 = nil }
    }
}
