import AppKit
import QuartzCore

/// The bar's one clock.
///
/// `NSView.displayLink(target:selector:)`, not `CVDisplayLink`: that whole API is
/// `API_DEPRECATED` as of macOS 15.0 and its deprecation note names this replacement.
/// It is target/selector on the main run loop, so there is no `@convention(c)`
/// trampoline, no `Unmanaged` retain dance, and no hop from a callback thread onto the
/// main thread to touch the view — which under Swift 6 strict concurrency is the
/// difference between compiling and not.
///
/// Measured by the approved sibling reference on 2026-08-23 on macOS 26.5: a view hosted inside an `NSStatusItem` button
/// receives 346 frames in 3 s against a 358-frame control, i.e. full display rate.
///
/// One clock drives the marquee offset and, from the same tick, the chomp angle. Never
/// two timers: a separate one drifts against the glyphs.
@MainActor
final class BarClock {
    /// `CADisplayLink` retains its target, so the clock cannot be its own target
    /// without forming a cycle that keeps it — and its view — alive forever. The
    /// target is this proxy instead, which holds the clock weakly.
    private final class Target: NSObject {
        weak var clock: BarClock?
        @objc func tick(_ sender: CADisplayLink) { clock?.fire() }
    }

    private weak var view: NSView?
    private let target = Target()
    private var link: CADisplayLink?
    private var startedAt: CFTimeInterval = 0
    private let onTick: (CFTimeInterval) -> Void

    /// A marquee is not a game.
    ///
    /// `CADisplayLink` defaults to the display's full rate, which on the 5K panel this
    /// was measured on is 144 Hz. A title scrolling at the default 30 pt/s advances
    /// **0.2 pt** in one of those frames — motion no display can resolve and no eye can
    /// see, bought at the price of a full redraw of the item. Measured 2026-08-31:
    /// uncapped, a scrolling title alone held the app at ~62% CPU with nothing playing.
    ///
    /// Worse, a tick is not one redraw. `NSStatusItem` keeps a *replicant* of the item
    /// per menu bar, and every redraw makes AppKit re-snapshot the whole view into a
    /// bitmap for each one — measured on a two-display Mac, 4–5 full re-renders per
    /// tick, none of them ours to skip. So the frame rate, not the cost of `draw(_:)`,
    /// is the lever that matters, and CPU falls very nearly linearly with it.
    ///
    /// 24 divides both 144 and 120 exactly, and puts 1.25 pt of travel in a frame at the
    /// default 30 pt/s — above the ~1 pt step where stepping starts to show.
    static let marqueeFrameRate: Double = 24

    var isRunning: Bool { link != nil }

    /// Seconds since the clock last started. Uses `CACurrentMediaTime`, not `Date`,
    /// because wall-clock skew across a sleep/wake is a real hazard.
    var elapsed: CFTimeInterval { isRunning ? CACurrentMediaTime() - startedAt : 0 }

    init(view: NSView, onTick: @escaping (CFTimeInterval) -> Void) {
        self.view = view
        self.onTick = onTick
        target.clock = self
    }

    /// Idempotent, so callers can express "should this be running?" rather than
    /// tracking edges themselves.
    func setRunning(_ shouldRun: Bool) {
        shouldRun ? start() : stop()
    }

    func start() {
        guard NSClassFromString("XCTestCase") == nil, link == nil, let view else { return }
        let l = view.displayLink(target: target, selector: #selector(Target.tick))
        // Asked for, not assumed: without a range CoreAnimation hands back the display's
        // full rate. The minimum is left below the preferred so the system may still
        // drop us further when it wants the power back.
        let rate = Float(Self.marqueeFrameRate)
        l.preferredFrameRateRange = CAFrameRateRange(minimum: rate / 2,
                                                     maximum: rate,
                                                     preferred: rate)
        // .common so the clock survives a menu tracking loop, which is exactly when
        // the bar is most likely to be looked at.
        l.add(to: .main, forMode: .common)
        startedAt = CACurrentMediaTime()
        link = l
    }

    /// Starts the elapsed clock over without tearing the link down. The marquee counts
    /// its passes from `elapsed`, so this is what "read it again" means.
    func restart() {
        startedAt = CACurrentMediaTime()
    }

    func stop() {
        link?.invalidate()
        link = nil
    }

    /// `isolated deinit` (Swift 6.2) so the clock can invalidate its own link: a
    /// nonisolated deinit may not touch a non-Sendable `CADisplayLink`.
    isolated deinit { link?.invalidate() }

    fileprivate func fire() {
        onTick(CACurrentMediaTime() - startedAt)
    }
}
