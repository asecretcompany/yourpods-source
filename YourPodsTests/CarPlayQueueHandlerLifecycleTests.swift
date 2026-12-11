import XCTest
@testable import YourPods

/// `didConnect` wraps `audioManager.onQueueChanged` (existing
/// handler runs first, then CarPlay's own `scheduleUpdate()`) instead of
/// replacing it outright — the existing handler is YourPodsApp's Watch-sync
/// closure (`YourPodsApp.swift`). Before this fix, `didDisconnect` never
/// restored it: every CarPlay plug cycle wrapped whatever was CURRENTLY
/// installed (the previous cycle's own wrapper, since it was never undone),
/// growing one extra `scheduleUpdate()` layer per connect with no bound.
///
/// `CPInterfaceController` has no public initializer outside the CarPlay
/// framework, so these tests cannot drive `didConnect`/`didDisconnect`
/// directly — they exercise the queue-handler wrap/unwrap logic through the
/// `testableWireQueueChangedHandler()` / `testableUnwireQueueChangedHandler()`
/// seam those methods delegate to (mirrors `AudioManager`'s
/// `testableHandleInterruption`/`testableHandleRouteChange` pattern: called
/// by production code AND directly by tests).
///
/// THE TRAP: counting how many times the ORIGINAL handler
/// fires cannot catch this bug. Wrapping N times still calls the original
/// handler exactly once per queue change — what grows is how many times
/// `scheduleUpdate()` (the CarPlay-side effect) fires per change. So these
/// tests assert on `scheduleUpdateInvocationCount`, a synchronous counter
/// incremented at the top of `scheduleUpdate()` (before its debounce-timer
/// guard) — added as a minimal test seam for exactly this reason, since
/// `scheduleUpdate()`'s real effect (a 0.8s debounced `updateContent()`) is
/// otherwise only observable by waiting out a real `Timer`.
@MainActor
final class CarPlayQueueHandlerLifecycleTests: XCTestCase {
    private var audioManager: AudioManager!
    private var service: CarPlayService!
    /// Whatever `CarPlayService.shared.audioManager` pointed to before this
    /// test touched it. Saved/restored rather than hard-nilled in
    /// `tearDown`, matching `CarPlayNetworkResilienceTests`'s precedent for
    /// mutating this same singleton property — `service` is process-wide
    /// (`static let shared`) and other test files could run after this one
    /// in the same process.
    private var savedAudioManager: AudioManager?

    override func setUp() async throws {
        try await super.setUp()
        service = CarPlayService.shared
        savedAudioManager = service.audioManager
        // Force a clean, unwrapped bookkeeping state regardless of what a
        // previous test (in this class or another) left behind, before
        // installing this test's own AudioManager instance below. Safe to
        // call against whatever `service.audioManager` currently is (nil or
        // otherwise) — `testableUnwireQueueChangedHandler()` is a no-op
        // unless `hasWrappedQueueChangedHandler` is set.
        service.testableUnwireQueueChangedHandler()
        audioManager = AudioManager()
        service.audioManager = audioManager
    }

    override func tearDown() async throws {
        service.testableUnwireQueueChangedHandler()
        audioManager.onQueueChanged = nil
        service.audioManager = savedAudioManager
        savedAudioManager = nil
        audioManager = nil
        service = nil
        try await super.tearDown()
    }

    // MARK: - The falsifying test

    /// Three connect/disconnect cycles, each properly unwound, followed by
    /// one more wire. If `didDisconnect`'s restore were missing (the actual
    /// bug), each wire would wrap the still-installed previous wrapper
    /// instead of the true original — so firing the handler after the
    /// fourth wire would invoke `scheduleUpdate()` four times for a single
    /// queue change, while the original handler would still fire exactly
    /// once (the trap). With the fix, restoring on every unwire means every
    /// wire always wraps the ORIGINAL exactly once, no matter how many
    /// cycles preceded it.
    func test_repeatedConnectDisconnectCycles_doNotGrowScheduleUpdateFanout() {
        var originalCallCount = 0
        audioManager.onQueueChanged = { originalCallCount += 1 }

        for _ in 0..<3 {
            service.testableWireQueueChangedHandler()
            service.testableUnwireQueueChangedHandler()
        }
        service.testableWireQueueChangedHandler()

        let before = service.scheduleUpdateInvocationCount
        audioManager.onQueueChanged?()

        XCTAssertEqual(originalCallCount, 1,
                       "the original (Watch-sync) handler must fire exactly once per queue change")
        XCTAssertEqual(service.scheduleUpdateInvocationCount - before, 1,
                       "scheduleUpdate() must fire exactly once per queue change regardless of how many prior connect/disconnect cycles ran — a growing wrap chain would fire it once per un-restored cycle")
    }

    // MARK: - Direct restoration seam

    /// After a single wire→unwire cycle, `onQueueChanged` must be genuinely
    /// restored — not merely "still calls the original," but with NO
    /// residual CarPlay effect at all.
    func test_unwire_restoresOriginalHandler_withNoResidualCarPlayEffect() {
        var originalCallCount = 0
        audioManager.onQueueChanged = { originalCallCount += 1 }

        service.testableWireQueueChangedHandler()
        XCTAssertNotNil(audioManager.onQueueChanged, "wiring must install a wrapper")

        service.testableUnwireQueueChangedHandler()

        let before = service.scheduleUpdateInvocationCount
        audioManager.onQueueChanged?()

        XCTAssertEqual(originalCallCount, 1)
        XCTAssertEqual(service.scheduleUpdateInvocationCount, before,
                       "after unwire, firing onQueueChanged must not trigger CarPlay's scheduleUpdate at all")
    }

    /// EDGE: nothing installed before connect (e.g. CarPlay connects before
    /// `YourPodsApp` wires the Watch-sync closure) — unwind must restore to
    /// nil, not leave CarPlay's own wrapper installed forever.
    func test_unwire_withNoPriorHandler_restoresNil() {
        audioManager.onQueueChanged = nil

        service.testableWireQueueChangedHandler()
        XCTAssertNotNil(audioManager.onQueueChanged)

        service.testableUnwireQueueChangedHandler()
        XCTAssertNil(audioManager.onQueueChanged)
    }

    /// A genuine second wire without an intervening unwire — the exact
    /// scenario behind this bug ("connect #1 sets wrapper1 ...;
    /// connect #2 sets wrapper2 = wrap(wrapper1)") — must be a no-op, not a
    /// second wrap. Tested directly against the seam rather than through
    /// `didConnect`'s dependency-race retry path, which `return`s before
    /// reaching the wrap and so never exercises this today.
    func test_wireCalledTwiceWithoutInterveningUnwire_doesNotDoubleWrap() {
        var originalCallCount = 0
        audioManager.onQueueChanged = { originalCallCount += 1 }

        service.testableWireQueueChangedHandler()
        service.testableWireQueueChangedHandler() // no unwire in between

        let before = service.scheduleUpdateInvocationCount
        audioManager.onQueueChanged?()

        XCTAssertEqual(originalCallCount, 1)
        XCTAssertEqual(service.scheduleUpdateInvocationCount - before, 1)
    }

    // MARK: - Nil-audioManager race (caught in code review before the Full gate)

    /// `didConnect` still calls the wire seam even when its deferred-init
    /// retry budget has run out with dependencies still nil (the "proceeding
    /// with available state" branch) — so wiring with `audioManager == nil`
    /// is a REACHABLE production path, not a hypothetical. If bookkeeping
    /// marked that as "wrapped" anyway, a later unwire — once `audioManager`
    /// had since been set, carrying its own real handler installed in the
    /// meantime (e.g. YourPodsApp's Watch-sync closure, assigned right
    /// after `audioManager` itself during composition-root init) — would
    /// overwrite that real handler with the `nil` stash captured from the
    /// failed wire, destroying it outright. This is worse than doing
    /// nothing: before this task, `didDisconnect` never touched
    /// `onQueueChanged` at all.
    func test_wireWithNilAudioManager_doesNotDestroyHandlerInstalledLater() {
        service.audioManager = nil
        service.testableWireQueueChangedHandler() // nothing to wrap — must not claim it did

        let laterManager = AudioManager()
        var sentinelCallCount = 0
        laterManager.onQueueChanged = { sentinelCallCount += 1 }
        service.audioManager = laterManager

        service.testableUnwireQueueChangedHandler() // must not touch laterManager's handler

        laterManager.onQueueChanged?()
        XCTAssertEqual(sentinelCallCount, 1,
                       "unwire must not destroy a handler installed after an earlier wire call found audioManager nil")

        // No manual cleanup needed here — tearDown() restores
        // `service.audioManager` to `savedAudioManager` regardless of what
        // this test assigned it to.
    }
}
