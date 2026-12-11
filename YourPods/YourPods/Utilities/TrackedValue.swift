import Foundation
import Observation

/// A value computed from observable state and recomputed only when something the computation read changes. Views read
/// `value`, a stored property, so a render (a playback tick) costs one property read. The pattern is
/// `MacMenuBarLiveSource.observePlayback()`: `withObservationTracking`, then an `onChange` that hops to the main actor and
/// re-runs only if its generation is still current.
///
/// The transcript reader and the episode sheet re-render on every playback tick, and neither may compute the source inputs
/// (a one-off pick, two settings levels, Ultra's file address) in `body`. They hold the inputs here: `track` runs the
/// computation once, and again on each change of what it read, never on a tick.
@MainActor @Observable
final class TrackedValue<Value: Equatable & Sendable> {
    private(set) var value: Value?
    /// The counting seam: how many times the computation has run. Read by tests; never by a view.
    @ObservationIgnored private(set) var computeCount = 0
    @ObservationIgnored private var compute: (@MainActor () -> Value?)?
    /// Bumped by every `track` and `stop`. A pending `onChange` carries the generation it was registered under and is dropped
    /// when that is no longer the current one.
    @ObservationIgnored private var generation: UInt = 0

    /// Replaces any earlier computation (a new generation), runs it now, and re-runs it on each change of what it read.
    func track(_ compute: @escaping @MainActor () -> Value?) {
        generation &+= 1
        self.compute = compute
        run(generation: generation)
    }

    /// Ends tracking (a new generation, so a pending onChange is dropped) and clears `value`.
    func stop() {
        generation &+= 1
        compute = nil
        if value != nil { value = nil }
    }

    private func run(generation current: UInt) {
        guard current == generation, let compute else { return }
        computeCount += 1
        // `value` is assigned after the tracking closure returns, so this object never depends on its own value.
        let next = withObservationTracking { compute() } onChange: { [weak self] in
            Task { @MainActor [weak self] in self?.run(generation: current) }
        }
        // An equal answer assigns nothing, so a view reading `value` is not invalidated by it.
        if next != value { value = next }
    }
}
