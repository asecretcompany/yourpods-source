import XCTest
import AVFoundation
import os
#if os(iOS)
import UIKit
#endif
@testable import YourPods

/// Audio-session activation must not run on the main thread.
///
/// `AVAudioSession.setActive(_:)` is "a relatively time consuming operation" —
/// Apple's own header wording. Every call site in `AudioManager` is `@MainActor`,
/// and `setupAudioSession()` (which now only configures; activation waits for a
/// play request) runs from `AudioManager.init`, which `YourPodsApp.init` calls
/// before the first frame. Synchronous session work there sits on the launch
/// critical path, and iOS says so in the console:
///
///     AVAudioSession_iOS.mm:978  This method can lead to UI unresponsiveness
///     if called on the main thread.
///
/// Apple's suggested remedy — `activate(options:completionHandler:)` — is
/// `API_AVAILABLE(ios(27.0))`, and this app's deployment floor is iOS 18. The
/// async API therefore does not exist for almost every device that runs this
/// build, so the fix is to keep the synchronous call and move it off the main
/// thread (`AVAudioSession` is documented thread-safe).
///
/// No sleeps anywhere here: activation is observed with `XCTestExpectation`, so
/// the class stays in the Smoke plan.
@MainActor
final class AudioSessionMainThreadTests: XCTestCase {

    /// Yields (no sleeping) until `condition` holds or `timeout` passes. The conditions read `AudioManager`, which is
    /// main-actor state, so they must not run inside an `XCTNSPredicateExpectation` block (evaluated on XCTest's own
    /// queue, where the executor check traps).
    private func waitUntil(timeout: TimeInterval = 5, _ condition: () -> Bool) async -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while !condition() {
            if Date() >= deadline { return false }
            await Task.yield()
        }
        return true
    }

    // MARK: - Fake

    /// Records, for each activation, whether it ran on the main thread.
    ///
    /// `@unchecked Sendable` behind an `NSLock` because it is written from the
    /// cooperative pool and read from the test's main actor — the same pattern
    /// `MediaIntentDonationService` already uses.
    private final class RecordingSessionActivator: AudioSessionActivating, @unchecked Sendable {
        private let lock = NSLock()
        private var _ranOnMainThread: [Bool] = []
        private var _expectation: XCTestExpectation?
        private var _configuredOnMainThread: [Bool] = []
        private var _configureExpectation: XCTestExpectation?

        /// One entry per `activate()` call: `true` iff it ran on the main thread.
        var ranOnMainThread: [Bool] { lock.withLock { _ranOnMainThread } }

        /// One entry per `configure()` call: `true` iff it ran on the main thread.
        var configuredOnMainThread: [Bool] { lock.withLock { _configuredOnMainThread } }

        /// Arm the next configuration (one-shot, as `expect(_:)` is).
        func expectConfigure(_ expectation: XCTestExpectation) {
            lock.withLock { _configureExpectation = expectation }
        }

        func configure() async {
            let pending = lock.withLock { () -> XCTestExpectation? in
                _configuredOnMainThread.append(Thread.isMainThread)
                let armed = _configureExpectation
                _configureExpectation = nil
                return armed
            }
            pending?.fulfill()
        }

        /// Arm the next activation. Re-armable so one fake can span several
        /// call sites (init, then `play()`) within a single test.
        func expect(_ expectation: XCTestExpectation) {
            lock.withLock { _expectation = expectation }
        }

        func activate() async {
            let pending = lock.withLock { () -> XCTestExpectation? in
                _ranOnMainThread.append(Thread.isMainThread)
                // One-shot: hand back the armed expectation and disarm it in the
                // same critical section. Without the disarm, a test that arms for
                // `init` and then calls `play()` fulfills the SAME expectation a
                // second time — an XCTest API violation that raises
                // NSInternalInconsistencyException and aborts the whole test
                // process before any assertion runs.
                let armed = _expectation
                _expectation = nil
                return armed
            }
            pending?.fulfill()
        }
    }

    // MARK: - Launch configures; only a play request activates

    /// Activating a `.playback` session, which does not mix, interrupts whatever another app is playing. Opening
    /// YourPods to browse must not stop the listener's music, so init only applies the category (which interrupts
    /// nothing) and leaves activation to a play request.
    func test_initConfiguresTheSession_withoutActivatingIt() {
        let activator = RecordingSessionActivator()
        let configured = expectation(description: "init configures the audio session")
        activator.expectConfigure(configured)

        let manager = AudioManager(sessionActivator: activator)
        defer { manager.stop() }
        wait(for: [configured], timeout: 5)

        XCTAssertEqual(activator.ranOnMainThread, [], """
            AudioManager.init activated the audio session. That interrupts another app's audio the moment \
            YourPods opens, before anyone has pressed play.
            """)
        XCTAssertEqual(activator.configuredOnMainThread, [false], "init configures exactly once, off the main thread")
    }

    // MARK: - Behaviour: the two call sites a test can drive directly

    /// The `play()` site. `play()` must stay synchronous (CarPlay cold-start
    /// depends on it, and `togglePlayPause()` branches on `isPlaying`), so only
    /// the activation itself moves off the main thread.
    func test_activatesOffTheMainThread_whenPlayIsCalled() throws {
        let activator = RecordingSessionActivator()
        let manager = AudioManager(sessionActivator: activator)
        defer { manager.stop() }
        let media = try PlayableAudioFixture()
        defer { media.cleanUp() }
        manager.testableInsertPlayerItem(media.url)   // play() with nothing to play is a no-op

        let playActivated = expectation(description: "play() activates the audio session")
        activator.expect(playActivated)
        manager.play()
        wait(for: [playActivated], timeout: 5)

        XCTAssertFalse(activator.ranOnMainThread.contains(true), """
            play() activated the audio session on the main thread.
            """)
    }

    /// EDGE: `play()` keeps its synchronous post-conditions. Moving activation
    /// off the main thread must not move `wantsPlayback`/`isPlaying` with it —
    /// `handleItemReadyToPlay()`'s re-kick is gated on both, and
    /// `togglePlayPause()` sends the next tap to `pause()` when `isPlaying` lags.
    func test_playStillSetsIntentSynchronously_whenActivationIsDeferred() async throws {
        let activator = RecordingSessionActivator()
        let manager = AudioManager(sessionActivator: activator)
        try await manager.awaitQueueRestoration()
        defer { manager.stop() }
        let media = try PlayableAudioFixture()
        defer { media.cleanUp() }
        manager.testableInsertPlayerItem(media.url)   // play() with nothing to play is a no-op

        manager.play()

        XCTAssertTrue(manager.wantsPlaybackForTest,
                      "play() must set wantsPlayback synchronously — handleItemReadyToPlay() gates its re-kick on it")
    }

    /// The ordering defect that moving activation off the main thread introduced.
    ///
    /// `play()` has no suspension point of its own, so under cooperative
    /// scheduling the activation `Task` cannot even begin until `play()` has
    /// returned. `startPlayerAtCurrentRate()` therefore always runs BEFORE
    /// activation starts — which was harmless while `setActive(true)` was a
    /// blocking call that had already completed, and is not harmless now.
    ///
    /// It matters on the interruption-resume path, which is unchanged by this
    /// work: a phone call or Siri makes iOS deactivate the session, then
    /// `handleAudioSessionInterruption`'s 0.3s `asyncAfter` calls
    /// `testableHandleInterruption(began: false, shouldResume: true)`, which calls
    /// `play()` (`AudioManager.swift:3342-3343`). The engine is started against a
    /// session that is *known* inactive, and the old synchronous activation was
    /// the only thing that used to prevent it.
    ///
    /// So the engine must be re-kicked once activation completes.
    func test_reKicksEngine_afterActivationCompletes_whenPlaybackStillWanted() async throws {
        let activator = RecordingSessionActivator()
        let manager = AudioManager(sessionActivator: activator)
        defer { manager.stop() }
        // play() waits for the saved queue to load; without this it is deferred and never starts the engine here.
        try await manager.awaitQueueRestoration()
        let media = try PlayableAudioFixture()
        defer { media.cleanUp() }
        manager.testableInsertPlayerItem(media.url)   // play() with nothing to play is a no-op

        manager.play()

        // Synchronously, the engine has been started exactly once — and possibly
        // against a session that is not active yet. That is the whole problem.
        XCTAssertEqual(manager.testableEngineStartCount, 1,
                       "play() must start the engine synchronously — CarPlay cold-start and togglePlayPause() depend on play()'s synchronous post-conditions")

        // Poll rather than wait on the activator's own expectation: that one is
        // fulfilled INSIDE activate(), while the re-kick happens after it returns,
        // so waiting on it would sample the state one step too early and pass
        // vacuously. No sleeps — this class stays in the Smoke plan.
        // Yield-poll on the main actor (the helper below), never an XCTNSPredicateExpectation: XCTest evaluates
        // that block on a queue of its own, where `MainActor.assumeIsolated` traps and kills the whole test process.
        _ = await waitUntil { manager.testableEngineStartCount >= 2 }

        XCTAssertGreaterThanOrEqual(manager.testableEngineStartCount, 2, """
            Once the session is actually active, the engine must be re-kicked — otherwise a \
            resume after a phone call starts the player against a dead session and plays nothing.
            Observed at the moment the re-kick should have fired: \
            player.rate=\(manager.testablePlayerRate), \
            wantsPlayback=\(manager.wantsPlaybackForTest), \
            engineStartCount=\(manager.testableEngineStartCount). \
            (These are the exact inputs to the re-kick guard in play(); whichever one is \
            unexpected is the reason the re-kick did not fire.)
            """)
    }

    /// EDGE: the re-kick must respect a pause that landed while activation was in
    /// flight. Reading live `wantsPlayback` rather than a captured value is what
    /// keeps this window from silently overriding the user.
    func test_doesNotReKickEngine_whenPlaybackWasPausedDuringActivation() async throws {
        let activator = RecordingSessionActivator()
        let manager = AudioManager(sessionActivator: activator)
        defer { manager.stop() }
        // play() waits for the saved queue to load; without this it is deferred and never starts the engine here.
        try await manager.awaitQueueRestoration()
        let media = try PlayableAudioFixture()
        defer { media.cleanUp() }
        manager.testableInsertPlayerItem(media.url)   // play() with nothing to play is a no-op

        manager.play()
        let afterPlay = manager.testableEngineStartCount
        manager.pause()   // lands before the activation Task resumes

        _ = await waitUntil { !manager.wantsPlaybackForTest }
        // Give the activation Task, which a wrong implementation would let re-kick, turns on the main actor.
        for _ in 0..<20 { await Task.yield() }

        XCTAssertEqual(manager.testableEngineStartCount, afterPlay,
                       "A pause during activation must cancel the re-kick — resuming audio the user just stopped is worse than the dead-session start the re-kick exists to fix")
    }

    // MARK: - Guard: the two call sites a test cannot drive cheaply
    //
    // `playEpisode`'s now-playing claim and the auto-advance re-activation both
    // need a real loaded asset to reach, so they are covered structurally
    // instead. Scoped deliberately to AudioManager.swift alone: that is where
    // all four call sites live, and the production activator
    // (AudioSessionActivator.swift) legitimately contains the real call, so a
    // wider scope would flag the fix itself. Naming the scope rather than
    // implying it — an unstated file scope is a silent allowlist.

    private func repoRoot() -> URL {
        var root = URL(fileURLWithPath: #filePath)
        root.deleteLastPathComponent()   // …/YourPodsTests
        root.deleteLastPathComponent()   // repo root
        return root
    }

    /// Lines in `source` that call `setActive(` in real code (comments stripped).
    /// 1-indexed to match how Xcode reports line numbers.
    static func directSessionSetterLines(in source: String, api: String) -> [Int] {
        stripBlockComments(source)
            .components(separatedBy: .newlines)
            .enumerated()
            .compactMap { index, line in
                let codeOnly = line.components(separatedBy: "//").first ?? line
                return codeOnly.contains("\(api)(") ? index + 1 : nil
            }
    }

    /// Removes `/* … */` spans while preserving newlines, so reported line
    /// numbers still line up with the original file.
    static func stripBlockComments(_ source: String) -> String {
        var result = ""
        result.reserveCapacity(source.count)
        let chars = Array(source)
        var i = 0
        var depth = 0
        while i < chars.count {
            if chars[i] == "/", i + 1 < chars.count, chars[i + 1] == "*" {
                depth += 1
                i += 2
                continue
            }
            if depth > 0, chars[i] == "*", i + 1 < chars.count, chars[i + 1] == "/" {
                depth -= 1
                i += 2
                continue
            }
            if depth > 0 {
                if chars[i] == "\n" { result.append("\n") }
                i += 1
                continue
            }
            result.append(chars[i])
            i += 1
        }
        return result
    }

    func test_audioManagerMakesNoDirectSetActiveCalls() throws {
        let path = repoRoot().appendingPathComponent("YourPods/YourPods/Audio/AudioManager.swift")
        let source = try String(contentsOf: path, encoding: .utf8)

        XCTAssertTrue(source.contains("final class AudioManager"),
                      "guard is misrooted — \(path.path) is not AudioManager.swift")

        let hits = Self.directSessionSetterLines(in: source, api: "setActive")

        XCTAssertTrue(hits.isEmpty, """
            AudioManager calls AVAudioSession.setActive(_:) directly at \
            line(s) \(hits.map(String.init).joined(separator: ", ")). Every call site \
            is @MainActor, so a direct call blocks the main thread — that is the \
            AVAudioSession_iOS.mm:978 hang-risk warning. Route it through \
            `sessionActivator.activate()` instead, which runs off the main actor.
            """)
    }

    func test_audioManagerMakesNoDirectSetCategoryCalls() throws {
        let source = try String(contentsOf: repoRoot().appendingPathComponent(
            "YourPods/YourPods/Audio/AudioManager.swift"), encoding: .utf8)
        let calls = Self.directSessionSetterLines(in: source, api: "setCategory")
        XCTAssertEqual(calls, [], "Category configuration must run through the injected off-main session operation")
    }

    /// The player must be retained before scheduling, and still read after the
    /// suspension. An ObjectIdentifier alone is only valid for the object's lifetime.
    static func retainsScheduledPlayer(in source: String) -> Bool {
        let code = stripBlockComments(source).components(separatedBy: .newlines)
            .map { $0.components(separatedBy: "//").first ?? $0 }.joined(separator: "\n")
        let pattern = #"let\s+(\w+)\s*=\s*(?:self\.)?player\s*;?\s*return\s+Task\s*\{[\s\S]*?await\s+[\s\S]*?(?:self\.)?player\s*===\s*\1"#
        return code.range(of: pattern, options: .regularExpression) != nil
    }

    func test_deferredActivationRetainsPlayerBeforeSchedulingUntilComparison() throws {
        let source = try String(contentsOf: repoRoot().appendingPathComponent(
            "YourPods/YourPods/Audio/AudioManager.swift"), encoding: .utf8)
        let helper = try XCTUnwrap(source.components(separatedBy: "func activatePlaybackSession").dropFirst().first)
            .components(separatedBy: "#endif")[0]
        XCTAssertTrue(Self.retainsScheduledPlayer(in: helper),
                      "Capture the actual player before scheduling and compare that retained object after activation; an ID can be reused after repeated resets")
    }

    func test_playerLifetimeGuardRejectsIdentifierOrLateCapture() {
        let cases: [(String, Bool)] = [
            ("let requestedPlayer = player\nreturn Task { await session.activate(); if player === requestedPlayer {} }", true),
            ("let p = self.player\nreturn Task { await session.activate(); if self.player === p {} }", true),
            ("let p = ObjectIdentifier(player)\nreturn Task { await session.activate(); if ObjectIdentifier(player) == p {} }", false),
            ("return Task { let p = player; await session.activate(); if player === p {} }", false),
            ("let p = player\nreturn Task { if player === p {} ; await session.activate() }", false),
            ("// let p = player\nreturn Task { await session.activate(); if player === p {} }", false),
        ]
        for (source, expected) in cases {
            XCTAssertEqual(Self.retainsScheduledPlayer(in: source), expected, source)
        }
    }

    // MARK: - Scanner self-checks (a guard that cannot fail is not evidence)

    private struct ScannerCase {
        let source: String
        let expected: [Int]
        let reason: String
    }

    func test_scannerCases() {
        let cases: [ScannerCase] = [
            ScannerCase(source: "try session.setActive(true)",
                        expected: [1],
                        reason: "must flag a real direct call"),
            ScannerCase(source: "/// notification arrives, and `setActive(true)` *succeeds* against the reset",
                        expected: [],
                        reason: "a doc comment naming the API must not be flagged — AudioManager.swift really does contain this line"),
            ScannerCase(source: "let ok = 1 // avoid setActive(true) here",
                        expected: [],
                        reason: "a trailing line comment must not be flagged"),
            ScannerCase(source: "/*\nsetActive(true)\n*/\ntry session.setActive(true)",
                        expected: [4],
                        reason: "block comments are stripped, and the surviving hit keeps its real line number"),
            ScannerCase(source: "await sessionActivator.activate()",
                        expected: [],
                        reason: "the corrected form must not be flagged"),
        ]

        for api in ["setActive", "setCategory"] {
            for scannerCase in cases {
                let source = scannerCase.source.replacingOccurrences(of: "setActive", with: api)
                XCTAssertEqual(Self.directSessionSetterLines(in: source, api: api), scannerCase.expected,
                               "\(api): \(scannerCase.reason)\nsource: \(source)")
            }
        }
    }
}

#if os(iOS)
@MainActor
final class AudioSessionConfigurationTests: XCTestCase {
    private var queueDefaults: IsolatedAudioSessionDefaults!

    override func setUp() async throws {
        try await super.setUp()
        queueDefaults = IsolatedAudioSessionDefaults()
    }

    override func tearDown() async throws {
        queueDefaults.cleanUp()
        queueDefaults = nil
        try await super.tearDown()
    }

    private final class Session: AudioSessionBackend {
        struct State {
            var configuration = AudioSessionConfiguration(category: .ambient, mode: .default, policy: .default, options: [])
            var events: [String] = []
            var mainThreads: [Bool] = []
            var received: [AudioSessionConfiguration] = []
            var failConfiguration = false
            var failActivation = false
            var inspections = 0
        }
        enum Failure: Error { case configuration, activation }
        let state = OSAllocatedUnfairLock(initialState: State())
        let onInspection: (@Sendable (Int) -> Void)?
        init(onInspection: (@Sendable (Int) -> Void)? = nil) { self.onInspection = onInspection }
        var configuration: AudioSessionConfiguration {
            let result = state.withLock { s in
                s.events.append("inspect")
                s.mainThreads.append(Thread.isMainThread)
                s.inspections += 1
                return (s.configuration, s.inspections)
            }
            onInspection?(result.1)
            return result.0
        }
        func configure(_ value: AudioSessionConfiguration) throws {
            try state.withLock { s in
                s.events.append("configure")
                s.mainThreads.append(Thread.isMainThread)
                s.received.append(value)
                if s.failConfiguration { throw Failure.configuration }
                s.configuration = value
            }
        }
        func activate() throws {
            try state.withLock { s in
                s.events.append("activate")
                s.mainThreads.append(Thread.isMainThread)
                if s.failActivation { throw Failure.activation }
            }
        }
    }

    func test_configuresBeforeActivating_andRunsAllOperationsOffMain() async {
        let session = Session()
        await AVAudioSessionActivator(session: session).activate()
        let result = session.state.withLock { $0 }
        XCTAssertEqual(result.events, ["inspect", "configure", "activate"])
        XCTAssertEqual(result.received, [.init(category: .playback, mode: .spokenAudio, policy: .longFormAudio, options: [])])
        XCTAssertFalse(result.mainThreads.contains(true))
    }

    /// `configure()` is the launch operation: it applies the playback configuration when the session does not have it,
    /// leaves a correct one alone, and never activates (activation interrupts other apps' audio).
    func test_configureAppliesThePlaybackConfiguration_withoutActivating() async {
        let cases: [(start: AudioSessionConfiguration, events: [String])] = [
            (.init(category: .soloAmbient, mode: .default, policy: .default, options: []), ["inspect", "configure"]),
            (.playback, ["inspect"]),
        ]
        for (start, expected) in cases {
            let session = Session()
            session.state.withLock { $0.configuration = start }
            await AVAudioSessionActivator(session: session).configure()
            let result = session.state.withLock { $0 }
            XCTAssertEqual(result.events, expected, "starting from \(start.category.rawValue)")
            XCTAssertEqual(result.received, expected.contains("configure") ? [.playback] : [])
            XCTAssertFalse(result.mainThreads.contains(true))
        }
    }

    func test_configurationErrorsSkipActivation_andLaterAttemptRetries() async {
        let session = Session()
        session.state.withLock { $0.failConfiguration = true }
        let activator = AVAudioSessionActivator(session: session)
        await activator.activate()
        XCTAssertEqual(session.state.withLock { $0.events }, ["inspect", "configure"])
        session.state.withLock { $0.failConfiguration = false; $0.events = [] }
        await activator.activate()
        XCTAssertEqual(session.state.withLock { $0.events }, ["inspect", "configure", "activate"])
    }

    func test_checksEveryConfigurationField_andDoesNotCacheReadinessAcrossReset() async {
        let correct = AudioSessionConfiguration(category: .playback, mode: .spokenAudio, policy: .longFormAudio, options: [])
        var variants = [correct, correct, correct, correct, correct]
        variants[1].category = .ambient
        variants[2].mode = .default
        variants[3].policy = .default
        variants[4].options = .mixWithOthers
        for (index, value) in variants.enumerated() {
            let session = Session()
            session.state.withLock { $0.configuration = value }
            let activator = AVAudioSessionActivator(session: session)
            await activator.activate()
            XCTAssertEqual(session.state.withLock { $0.events }, index == 0 ? ["inspect", "activate"] : ["inspect", "configure", "activate"])
            session.state.withLock { $0.configuration = .init(category: .ambient, mode: .default, policy: .default, options: []); $0.events = [] }
            await activator.activate()
            XCTAssertEqual(session.state.withLock { $0.events }, ["inspect", "configure", "activate"], "reset must invalidate system configuration")
        }
    }

    func test_activationErrorCompletes_andNextAttemptCanActivate() async {
        let session = Session()
        session.state.withLock { $0.failActivation = true }
        let activator = AVAudioSessionActivator(session: session)
        await activator.activate()
        session.state.withLock { $0.failActivation = false; $0.events = [] }
        await activator.activate()
        XCTAssertEqual(session.state.withLock { $0.events }, ["inspect", "activate"])
    }

    private struct ReportingActivator: AudioSessionActivating {
        let session: Session
        let completed: XCTestExpectation
        func activate() async {
            // Distinct instances must still serialize the process-wide session.
            await AVAudioSessionActivator(session: session).activate()
            completed.fulfill()
        }
        func configure() async {
            await AVAudioSessionActivator(session: session).configure()
            completed.fulfill()
        }
    }

    func test_initAndPlayRemainResponsive_whileSharedConfigurationIsHeld() async throws {
        let inspected = expectation(description: "startup inspection began off main")
        let completed = expectation(description: "init and play operations completed")
        completed.expectedFulfillmentCount = 2
        let release = DispatchSemaphore(value: 0)
        let session = Session { index in
            if index == 1 {
                inspected.fulfill()
                release.wait() // Only the backend worker waits, never MainActor.
            }
        }
        defer { release.signal() }
        let manager = AudioManager(sessionActivator: ReportingActivator(session: session, completed: completed), queueDefaults: queueDefaults.defaults)
        defer { manager.stop() }
        await fulfillment(of: [inspected], timeout: 5)
        // play() waits for the saved queue to load; without this it can be deferred and start nothing here.
        try await manager.awaitQueueRestoration()
        let media = try PlayableAudioFixture()
        defer { media.cleanUp() }
        manager.testableInsertPlayerItem(media.url)   // play() with nothing to play is a no-op
        // Init returned and MainActor is available while configuration is held.
        manager.play()
        XCTAssertTrue(manager.wantsPlaybackForTest)
        XCTAssertEqual(manager.testableEngineStartCount, 1)
        manager.pause()
        release.signal()
        await fulfillment(of: [completed], timeout: 5)
        let result = session.state.withLock { $0 }
        XCTAssertEqual(result.events, ["inspect", "configure", "inspect", "activate"])
        XCTAssertFalse(result.mainThreads.contains(true))
    }

    func test_cancelledQueuedCallerCompletesOnce_andAnotherInstanceCanRetry() async {
        let inspected = expectation(description: "queued operation held")
        let release = DispatchSemaphore(value: 0)
        let session = Session { index in
            if index == 1 { inspected.fulfill(); release.wait() }
        }
        defer { release.signal() }
        let first = Task { await AVAudioSessionActivator(session: session).activate() }
        await fulfillment(of: [inspected], timeout: 5)
        first.cancel()
        release.signal()
        await first.value
        await AVAudioSessionActivator(session: session).activate()
        XCTAssertEqual(session.state.withLock { $0.events }, ["inspect", "configure", "activate", "inspect", "activate"])
    }

}
#endif

#if os(iOS)
@MainActor
final class AudioSessionCompletionTests: XCTestCase {
    private var queueDefaults: IsolatedAudioSessionDefaults!

    override func setUp() async throws {
        try await super.setUp()
        queueDefaults = IsolatedAudioSessionDefaults()
    }

    override func tearDown() async throws {
        queueDefaults.cleanUp()
        queueDefaults = nil
        try await super.tearDown()
    }

    private final class HeldActivator: AudioSessionActivating {
        struct State {
            var next = 0
            var holding = true
            var pending: [Int: CheckedContinuation<Void, Never>] = [:]
        }
        let state = OSAllocatedUnfairLock(initialState: State())
        let calls: [XCTestExpectation]
        init(calls: [XCTestExpectation]) { self.calls = calls }
        func activate() async {
            await withCheckedContinuation { continuation in
                let result = state.withLock { s -> (Int, Bool) in
                    let index = s.next
                    s.next += 1
                    if s.holding { s.pending[index] = continuation }
                    return (index, s.holding)
                }
                if calls.indices.contains(result.0) { calls[result.0].fulfill() }
                if !result.1 { continuation.resume() }
            }
        }
        /// Numbered and held like an activation: init's `configure()` is call 0, so the indices below name the
        /// same calls they did when init activated.
        func configure() async { await activate() }
        func release(_ index: Int) { state.withLock { $0.pending.removeValue(forKey: index) }?.resume() }
        func drain() {
            let pending = state.withLock { s in
                s.holding = false
                let values = Array(s.pending.values)
                s.pending = [:]
                return values
            }
            pending.forEach { $0.resume() }
        }
    }

    func test_deferredKickHonorsLiveIntentCancellationAndPlayerIdentity() async throws {
        let media = try PlayableAudioFixture()
        defer { media.cleanUp() }
        for action in ["wanted", "pause", "reset", "reset-twice", "cancel"] {
            let calls = (0..<3).map { expectation(description: "\(action) activation \($0)") }
            let activator = HeldActivator(calls: calls)
            defer { activator.drain() }
            let manager = AudioManager(sessionActivator: activator, queueDefaults: queueDefaults.defaults)
            try await manager.awaitQueueRestoration()
            await fulfillment(of: [calls[0]], timeout: 5)
            activator.release(0)
            manager.testableInsertPlayerItem(media.url)   // play() with nothing to play is a no-op
            manager.play()
            XCTAssertTrue(manager.wantsPlaybackForTest)
            XCTAssertEqual(manager.testableEngineStartCount, 1)
            await fulfillment(of: [calls[1]], timeout: 5)
            let identity = manager.testablePlayerIdentity
            let completion = manager.activatePlaybackSession()
            await fulfillment(of: [calls[2]], timeout: 5)
            let starts = manager.testableEngineStartCount
            switch action {
            case "pause": manager.pause()
            case "reset", "reset-twice":
                manager.isPlaying = false
                manager.testableHandleMediaServicesReset()
                if action == "reset-twice" { manager.testableHandleMediaServicesReset() }
                XCTAssertNotEqual(manager.testablePlayerIdentity, identity)
            case "cancel": completion.cancel()
            default: break
            }
            activator.release(2)
            await completion.value
            XCTAssertEqual(manager.testableEngineStartCount, starts + (action == "wanted" ? 1 : 0), action)
            manager.stop()
        }
    }

    /// Counts both session operations; neither waits.
    private final class CountingSession: AudioSessionActivating {
        struct Counts { var configures = 0; var activations = 0 }
        private let counts = OSAllocatedUnfairLock(initialState: Counts())
        var snapshot: Counts { counts.withLock { $0 } }
        func configure() async { counts.withLock { $0.configures += 1 } }
        func activate() async { counts.withLock { $0.activations += 1 } }
    }

    /// Yields (no sleeping) until `condition` holds or 5 s pass, on the main actor (the conditions read `AudioManager`).
    private func waitUntil(_ condition: () -> Bool) async {
        let deadline = Date().addingTimeInterval(5)
        while !condition(), Date() < deadline { await Task.yield() }
    }

    /// EDGE: a media-services reset rebuilds the audio stack. While paused it re-applies the category and claims
    /// nothing, as launch does: activating would interrupt another app's audio for someone not listening to us. While
    /// playback is wanted, the reload it starts claims the session, as every play does.
    func test_mediaServicesReset_activatesOnlyWhenPlaybackIsWanted() async throws {
        for wanted in [false, true] {
            let session = CountingSession()
            let manager = AudioManager(urlResolver: Resolver(), sessionActivator: session, queueDefaults: queueDefaults.defaults)
            try await manager.awaitQueueRestoration()
            func calls() -> Int { session.snapshot.configures + session.snapshot.activations }
            // Init's own session call, whichever it is, lands before the reset is measured.
            await waitUntil { calls() >= 1 }
            manager.currentItem = QueueItem(id: "reset", title: "Reset", podcastTitle: "Podcast",
                                            audioUrl: "https://example.com/reset.mp3", artworkUrl: nil,
                                            durationSeconds: 1800, positionSeconds: 120,
                                            podcastUrl: "https://example.com/feed", pubDate: nil)
            manager.setWantsPlaybackForTest(wanted)
            let before = session.snapshot
            manager.isPlaying = false
            manager.testableHandleMediaServicesReset()

            await waitUntil { calls() > before.configures + before.activations }
            if wanted { await waitUntil { session.snapshot.activations > before.activations } }
            for _ in 0..<20 { await Task.yield() }

            let activations = session.snapshot.activations - before.activations
            if wanted {
                XCTAssertGreaterThanOrEqual(activations, 1, "a reset mid-listen must reload and claim the session again")
            } else {
                XCTAssertEqual(activations, 0, """
                    A media-services reset while paused activated the audio session, interrupting another app's \
                    audio for a listener who is not playing anything here.
                    """)
                XCTAssertGreaterThan(session.snapshot.configures, before.configures,
                                     "the reset drops the session to its default category: it must re-apply ours")
            }
            manager.stop()
        }
    }

    private actor Resolver: EpisodeURLResolving {
        private(set) var calls = 0
        func resolveUrl(_ originalUrl: String, headers: [String: String]?) async -> String {
            calls += 1
            return "http://["
        }
        func invalidate(_ url: String) async {}
    }

    func test_cancelledOrResetLoadDoesNotContinuePastActivation() async {
        for action in ["cancel", "reset"] {
            let calls = (0..<2).map { expectation(description: "\(action) load activation \($0)") }
            let activator = HeldActivator(calls: calls)
            let resolver = Resolver()
            let manager = AudioManager(urlResolver: resolver, sessionActivator: activator, queueDefaults: queueDefaults.defaults)
            await fulfillment(of: [calls[0]], timeout: 5)
            activator.release(0)
            let item = QueueItem(id: "held", title: "Held", podcastTitle: "Podcast", audioUrl: "https://example.com/held.mp3", artworkUrl: nil, durationSeconds: 1800, positionSeconds: 21, podcastUrl: "https://example.com/feed", pubDate: nil)
            let load = Task { await manager.playEpisode(item) }
            await fulfillment(of: [calls[1]], timeout: 5)
            if action == "cancel" { load.cancel() }
            else { manager.isPlaying = false; manager.testableHandleMediaServicesReset() }
            activator.release(1)
            await load.value
            let resolutions = await resolver.calls
            XCTAssertEqual(resolutions, 0, action)
            // A cancelled load is abandoned for good. A media-services reset aborts the load
            // too, but the listener still wants this episode, so the reset reloads it on the
            // rebuilt player (gap3-2): that reload is a NEW load, parked in the held
            // activation, and it has not resolved a URL either.
            if action == "reset" {
                let deadline = Date().addingTimeInterval(5)
                while !manager.testableIsLoadingNewEpisode && Date() < deadline { await Task.yield() }
            }
            XCTAssertEqual(manager.testableIsLoadingNewEpisode, action == "reset", action)
            XCTAssertEqual(manager.testableEngineStartCount, 0, action)
            manager.stop()
            activator.drain()
        }
    }

    func test_supersededActivationLeavesTheNewerLoadInControl() async {
        let calls = (0..<3).map { expectation(description: "load activation \($0)") }
        let activator = HeldActivator(calls: calls)
        let resolver = Resolver()
        let manager = AudioManager(urlResolver: resolver, sessionActivator: activator, queueDefaults: queueDefaults.defaults)
        defer { manager.stop(); activator.drain() }
        await fulfillment(of: [calls[0]], timeout: 5)
        activator.release(0)
        let oldItem = QueueItem(id: "old", title: "Old", podcastTitle: "Podcast", audioUrl: "https://example.com/old.mp3", artworkUrl: nil, durationSeconds: 1800, positionSeconds: 0, podcastUrl: "https://example.com/feed", pubDate: nil)
        let newItem = QueueItem(id: "new", title: "New", podcastTitle: "Podcast", audioUrl: "https://example.com/new.mp3", artworkUrl: nil, durationSeconds: 1800, positionSeconds: 0, podcastUrl: "https://example.com/feed", pubDate: nil)
        let oldLoad = Task { await manager.playEpisode(oldItem) }
        await fulfillment(of: [calls[1]], timeout: 5)
        let newLoad = Task { await manager.playEpisode(newItem) }
        await fulfillment(of: [calls[2]], timeout: 5)
        oldLoad.cancel()
        activator.release(1)
        await oldLoad.value
        let resolutions = await resolver.calls
        XCTAssertEqual(resolutions, 0)
        XCTAssertEqual(manager.currentItem?.id, "new")
        XCTAssertTrue(manager.testableIsLoadingNewEpisode)
        XCTAssertTrue(manager.isBuffering)
        activator.release(2)
        await newLoad.value
        XCTAssertFalse(manager.testableIsLoadingNewEpisode)
    }

}
#endif

#if os(iOS)
@MainActor
private final class IsolatedAudioSessionDefaults {
    let name = "AudioSessionTests-\(UUID().uuidString)"
    let defaults: UserDefaults
    init() { defaults = UserDefaults(suiteName: name)! }
    func cleanUp() { defaults.removePersistentDomain(forName: name) }
}

@MainActor
final class AudioSessionQueueDefaultsTests: XCTestCase {
    private struct NoSession: AudioSessionActivating { func activate() async {} }

    private func item(_ id: String) -> QueueItem {
        QueueItem(id: id, title: id, podcastTitle: "Podcast", audioUrl: "https://example.com/\(id).mp3", artworkUrl: nil, durationSeconds: 1000, positionSeconds: 0, podcastUrl: "https://example.com/feed", pubDate: nil)
    }

    func test_restoresEachInjectedQueueWithoutWritingHostDefaults() async throws {
        // Restore is read-only while isRestoringQueue is set. This RED never
        // calls stop, play or persist before the injected write boundary exists.
        for index in 1...2 {
            let isolated = IsolatedAudioSessionDefaults()
            defer { isolated.cleanUp() }
            let current = item("current-\(index)")
            let queued = item("queued-\(index)")
            let eventTime = Date(timeIntervalSince1970: Double(index * 100))
            isolated.defaults.set(try JSONEncoder().encode(current), forKey: "savedCurrentItem")
            isolated.defaults.set(try JSONEncoder().encode([queued]), forKey: "savedQueue")
            isolated.defaults.set(index * 10, forKey: "savedCurrentPosition")
            isolated.defaults.set(eventTime, forKey: "savedPlaybackEventTime")
            let manager = AudioManager(sessionActivator: NoSession(), queueDefaults: isolated.defaults)
            try await manager.restoreQueue()
            XCTAssertEqual(manager.currentItem?.id, current.id)
            XCTAssertEqual(manager.queue.map(\.id), [queued.id])
            XCTAssertEqual(manager.currentPosition, Double(index * 10))
            XCTAssertEqual(manager.playbackEventTime, eventTime)
        }
    }

    private struct InvalidURLResolver: EpisodeURLResolving {
        func resolveUrl(_ originalUrl: String, headers: [String: String]?) async -> String { "http://[" }
        func invalidate(_ url: String) async {}
    }

    /// The cold resume seeds from the position restored from the injected suite (`restoreQueue`) and
    /// kept live since, never from the suite at resume time (gap2-2): that key only trails the live
    /// position (persistence is on a timer), so a value written there after the restore is stale
    /// by construction here. This test used to pin the opposite ("a newer saved position must be read").
    func test_coldResumeSeedsFromTheRestoredLivePosition_notFromTheSuiteAtResumeTime() async throws {
        let isolated = IsolatedAudioSessionDefaults()
        defer { isolated.cleanUp() }
        isolated.defaults.set(try JSONEncoder().encode(item("resume")), forKey: "savedCurrentItem")
        isolated.defaults.set(12, forKey: "savedCurrentPosition")
        let manager = AudioManager(urlResolver: InvalidURLResolver(), sessionActivator: NoSession(), queueDefaults: isolated.defaults)
        defer { manager.stop() }
        try await manager.restoreQueue()
        XCTAssertEqual(manager.currentPosition, 12, "scaffolding: the injected suite is what the restore reads")
        isolated.defaults.set(72, forKey: "savedCurrentPosition")
        await manager.resumePlayback()
        XCTAssertEqual(manager.currentPosition, 12)
        XCTAssertEqual(manager.testableEngineStartCount, 0)
    }

    static func usesInjectedDefaults(in source: String) -> Bool {
        let code = AudioSessionMainThreadTests.stripBlockComments(source)
            .components(separatedBy: .newlines)
            .map { $0.components(separatedBy: "//").first ?? $0 }.joined(separator: "\n")
        return code.contains("queueDefaults") && !code.contains("UserDefaults.standard")
    }

    func test_allQueuePersistenceBoundariesUseTheInjectedSuite() throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        let source = try String(contentsOf: root.appendingPathComponent("YourPods/YourPods/Audio/AudioManager.swift"), encoding: .utf8)
        // `resumePlayback()` is no longer a persistence boundary: it seeds from the live position (gap2-2).
        let delegatedBoundaries = [
            ("persistQueue()", "captureQueueSnapshot"),
            ("restoreQueue()", "QueueTaskWait.value"),
            ("persistQueueToDisk()", "persistQueue()"),
        ]
        for (name, delegatedCall) in delegatedBoundaries {
            let body = try XCTUnwrap(source.components(separatedBy: "func " + name).dropFirst().first)
                .components(separatedBy: "\n    }")[0]
            XCTAssertTrue(body.contains(delegatedCall), name)
            XCTAssertFalse(body.contains("UserDefaults.standard"), name)
        }
        let mirror = try XCTUnwrap(source.components(separatedBy: "private func acceptQueueReceipt(").dropFirst().first)
            .components(separatedBy: "\n    }")[0]
        XCTAssertTrue(Self.usesInjectedDefaults(in: mirror), "only a completed receipt writes the injected compatibility mirror")
    }

    func test_queueDefaultsBoundaryScannerControls() {
        let cases: [(String, Bool)] = [
            ("let defaults = queueDefaults; defaults.set(data, forKey: key)", true),
            ("let defaults = UserDefaults.standard; defaults.set(data, forKey: key)", false),
            ("queueDefaults.set(data, forKey: key); UserDefaults.standard.synchronize()", false),
            ("// queueDefaults\nlet defaults = UserDefaults.standard", false),
            ("/* UserDefaults.standard */ queueDefaults.synchronize()", true),
        ]
        for (source, expected) in cases { XCTAssertEqual(Self.usesInjectedDefaults(in: source), expected, source) }
    }

    func test_persistsUnchangedQueueKeysAndSchemaIntoIndependentSuites() async throws {
        let first = IsolatedAudioSessionDefaults()
        let second = IsolatedAudioSessionDefaults()
        defer { first.cleanUp(); second.cleanUp() }
        let firstTime = Date(timeIntervalSince1970: 1234)
        let secondTime = Date(timeIntervalSince1970: 5678)
        let a = AudioManager(now: { firstTime }, sessionActivator: NoSession(), queueDefaults: first.defaults)
        let b = AudioManager(now: { secondTime }, sessionActivator: NoSession(), queueDefaults: second.defaults)
        defer { a.stop(); b.stop() }
        try await a.awaitQueueRestoration()
        try await b.awaitQueueRestoration()
        a.currentItem = item("a")
        a.currentPosition = 42
        a.appendToQueue([item("next-a")])
        _ = try await a.flushQueuePersistence()
        b.currentItem = item("b")
        b.currentPosition = 84
        _ = try await b.flushQueuePersistence()
        for (defaults, id, position, eventTime, queued) in [
            (first.defaults, "a", 42.0, firstTime, ["next-a"]),
            (second.defaults, "b", 84.0, secondTime, []),
        ] {
            let currentData = try XCTUnwrap(defaults.data(forKey: "savedCurrentItem"))
            let queueData = try XCTUnwrap(defaults.data(forKey: "savedQueue"))
            let current = try JSONDecoder().decode(QueueItem.self, from: currentData)
            XCTAssertEqual(current.id, id)
            XCTAssertEqual(current.positionSeconds, Int(position))
            XCTAssertEqual(try JSONDecoder().decode([QueueItem].self, from: queueData).map(\.id), queued)
            XCTAssertEqual(defaults.double(forKey: "savedCurrentPosition"), position)
            XCTAssertEqual(defaults.object(forKey: "savedPlaybackEventTime") as? Date, eventTime)
        }
        a.stop()
        _ = try await a.flushQueuePersistence()
        XCTAssertNil(first.defaults.data(forKey: "savedCurrentItem"))
        XCTAssertEqual(try JSONDecoder().decode(QueueItem.self, from: XCTUnwrap(second.defaults.data(forKey: "savedCurrentItem"))).id, "b")
    }
}
#endif


#if os(iOS)
@MainActor
final class AudioTransitionOwnershipTests: XCTestCase {
    private actor Session: AudioSessionActivating {
        private var calls = 0
        private let held: Set<Int>
        private var releases: [Int: CheckedContinuation<Void, Never>] = [:]
        private var arrivals: [Int: CheckedContinuation<Void, Never>] = [:]
        init(held: Set<Int>) { self.held = held }
        func activate() async {
            calls += 1
            let index = calls
            if held.contains(index) {
                await withCheckedContinuation { continuation in
                    releases[index] = continuation
                    arrivals.removeValue(forKey: index)?.resume()
                }
            } else { arrivals.removeValue(forKey: index)?.resume() }
        }
        func waitForCall(_ index: Int) async {
            if calls >= index { return }
            await withCheckedContinuation { arrivals[index] = $0 }
        }
        /// Numbered like an activation: init's `configure()` is call 1, so the held indices name the same calls
        /// they did when init activated.
        func configure() async { await activate() }
        func release(_ index: Int) { releases.removeValue(forKey: index)?.resume() }
        func count() -> Int { calls }
    }

    private actor SeekGate {
        private var arrived = false
        private var release: CheckedContinuation<Void, Never>?
        private var arrival: CheckedContinuation<Void, Never>?
        func hold() async {
            await withCheckedContinuation { release = $0; arrived = true; arrival?.resume(); arrival = nil }
        }
        func waitForArrival() async {
            if arrived { return }
            await withCheckedContinuation { arrival = $0 }
        }
        func open() { release?.resume(); release = nil }
    }

    private final class Lease: @unchecked Sendable {
        struct State {
            var begins = 0
            var ends = 0
            var expiration: (@Sendable () -> Void)?
            var onEnd: (@Sendable () -> Void)?
        }
        private let state = OSAllocatedUnfairLock(initialState: State())
        func acquire(_ name: String) -> (@Sendable () -> Void)? {
            SuspensionGuard.acquireBackgroundTask(name: name, begin: { _, expire in
                state.withLock { $0.begins += 1; $0.expiration = expire }
                return UIBackgroundTaskIdentifier(rawValue: 77)
            }, end: { [self] _ in
                let notify = state.withLock { $0.ends += 1; return $0.onEnd }
                notify?()
            })
        }
        func expectEnd(_ done: XCTestExpectation) { state.withLock { $0.onEnd = { done.fulfill() } } }
        var counts: [Int] { state.withLock { [$0.begins, $0.ends] } }
        func expire() { state.withLock { $0.expiration }?() }
    }

    @MainActor private final class Fixture {
        let defaults = IsolatedAudioSessionDefaults()
        let media: PlayableAudioFixture
        let session: Session
        let resolver = GatedURLResolver()
        let lease = Lease()
        let audio: AudioManager
        init(held: Set<Int>) async throws {
            media = try PlayableAudioFixture()
            session = Session(held: held)
            let recorder = lease
            audio = AudioManager(urlResolver: resolver, sessionActivator: session, queueDefaults: defaults.defaults,
                                 queueTransitionProtection: { recorder.acquire($0) })
            try await audio.awaitQueueRestoration()
        }
        func item(_ id: String, streamed: Bool = false) -> QueueItem {
            var item = QueueItem(id: id, title: id, podcastTitle: "Podcast",
                                 audioUrl: "https://transition.example/\(id).mp3", artworkUrl: nil,
                                 durationSeconds: 600, positionSeconds: 0,
                                 podcastUrl: "https://transition.example/feed", pubDate: nil)
            if !streamed { item.localFileUrl = media.url }
            return item
        }
        func readyToFinish() {
            audio.currentItem = item("a")
            audio.appendToQueue([item("b"), item("c")])
            audio.testableSetPlaybackState(position: 600, duration: 600)
            audio.setWantsPlaybackForTest(true)
        }
        func cleanUp() { audio.stop(); media.cleanUp(); defaults.cleanUp() }
    }

    func test_outerAndInnerAutoAdvanceHonorNewerIntentAndRetainQueue() async throws {
        // No "reset" rows: a media-services reset while the listener still wants playback re-issues
        // the interrupted advance on the rebuilt player rather than leaving silence (gap3-2), so
        // "nothing new starts" is not its contract. `AudioManagerEpisodeSwitchTests` covers it.
        for boundary in [2, 3] { // init=1, outer activation=2, inner load activation=3
            for action in ["pause", "stop", "selection", "cancel"] {
                let f = try await Fixture(held: [boundary])
                await f.session.waitForCall(1)
                f.readyToFinish()
                let transition = try XCTUnwrap(f.audio.testableDeliverEndOfItem())
                await f.session.waitForCall(boundary)
                // The outer wait is before playEpisode, so b is still upcoming. The inner wait is
                // inside it: b was adopted, is the current episode and has left Up Next (xsurface-5).
                let queueAtWait = boundary == 2 ? ["b", "c"] : ["c"]
                XCTAssertEqual(f.audio.queue.map(\.id), queueAtWait, "Up Next at await \(boundary)")
                let selectedBefore = f.audio.currentItem?.id
                switch action {
                case "pause": f.audio.pause()
                case "stop": f.audio.stop()
                case "selection": await f.audio.playEpisode(f.item("winner"), autoPlay: false)
                case "cancel": transition.cancel()
                default: break
                }
                let winnerBuffering = f.audio.isBuffering
                await f.session.release(boundary)
                await transition.value
                // Stop and a newer selection abandon the load of an episode the listener never
                // heard: it goes back to the head of Up Next. Pause and cancel leave it the (paused)
                // current episode, so at the inner wait they do not list it a second time.
                let queueAfter = boundary == 3 && (action == "pause" || action == "cancel") ? ["c"] : ["b", "c"]
                XCTAssertEqual(f.audio.queue.map(\.id), queueAfter, "\(boundary) \(action)")
                XCTAssertEqual(f.audio.currentItem?.id, action == "selection" ? "winner" : action == "stop" ? nil : selectedBefore,
                               "stale automatic work must not choose a new item: \(boundary) \(action)")
                XCTAssertEqual(f.audio.testableEngineStartCount, 0, "\(boundary) \(action)")
                XCTAssertFalse(f.audio.testableIsLoadingNewEpisode)
                XCTAssertFalse(f.audio.testableIsAdvancingQueue)
                if action == "selection" { XCTAssertEqual(f.audio.isBuffering, winnerBuffering) }
                else { XCTAssertFalse(f.audio.isBuffering) }
                XCTAssertEqual(f.lease.counts, [1, 1], "owned assertion released once: \(boundary) \(action)")
                f.cleanUp()
            }
        }
    }

    func test_directLoadHonorsPauseStopAndCancellationAcrossActivationResolutionAndSeek() async throws {
        // No "reset" rows, for the reason given in the test above (gap3-2).
        for boundary in ["activation", "resolution", "seek"] {
            for action in ["pause", "stop", "cancel", "selection"] {
                let f = try await Fixture(held: boundary == "activation" ? [2] : [])
                await f.session.waitForCall(1)
                let item = f.item("b", streamed: boundary == "resolution")
                f.audio.appendToQueue([item, f.item("c")])
                let seek = SeekGate()
                if boundary == "seek" { f.audio.testableSeekWindowHook = { await seek.hold() } }
                if boundary == "resolution" {
                    await f.resolver.hold(item.audioUrl)
                    await f.resolver.stub(item.audioUrl, resolvesTo: f.media.url.absoluteString)
                }
                let task = Task { await f.audio.playEpisode(item, initialPosition: boundary == "seek" ? 0.25 : nil) }
                switch boundary {
                case "activation": await f.session.waitForCall(2)
                case "resolution": await f.resolver.waitUntilHolding(item.audioUrl)
                default: await seek.waitForArrival()
                }
                switch action {
                case "pause": f.audio.pause()
                case "stop": f.audio.stop()
                case "selection": await f.audio.playEpisode(f.item("winner"), autoPlay: false)
                default: task.cancel()
                }
                let winnerBuffering = f.audio.isBuffering
                if boundary == "activation" { await f.session.release(2) }
                if boundary == "resolution" { await f.resolver.release(item.audioUrl) }
                if boundary == "seek" { await seek.open() }
                await task.value
                XCTAssertEqual(f.audio.testableEngineStartCount, 0, "\(boundary) \(action)")
                XCTAssertEqual(f.audio.currentItem?.id, action == "selection" ? "winner" : action == "stop" ? nil : "b", "\(boundary) \(action)")
                // b leaves Up Next when the load adopts it (xsurface-5). A pause or a cancel leaves it
                // the current episode, so it stays out; a stop or a newer selection abandons a load
                // nobody heard, and puts it back at the head.
                XCTAssertEqual(f.audio.queue.map(\.id), action == "pause" || action == "cancel" ? ["c"] : ["b", "c"],
                               "adopted at entry, put back when the load is abandoned: \(boundary) \(action)")
                XCTAssertFalse(f.audio.testableIsLoadingNewEpisode)
                if action == "selection" { XCTAssertEqual(f.audio.isBuffering, winnerBuffering) }
                else { XCTAssertFalse(f.audio.isBuffering) }
                f.audio.testableSeekWindowHook = nil
                f.cleanUp()
            }
        }
    }

    func test_oldAdvanceCleanupCannotClearANewerHeldLoad() async throws {
        let f = try await Fixture(held: [2])
        await f.session.waitForCall(1)
        f.readyToFinish()
        let old = try XCTUnwrap(f.audio.testableDeliverEndOfItem())
        await f.session.waitForCall(2)
        let winner = f.item("winner", streamed: true)
        await f.resolver.hold(winner.audioUrl)
        await f.resolver.stub(winner.audioUrl, resolvesTo: f.media.url.absoluteString)
        let newer = Task { await f.audio.playEpisode(winner, autoPlay: false) }
        await f.resolver.waitUntilHolding(winner.audioUrl)
        await f.session.release(2)
        await old.value
        XCTAssertEqual(f.audio.currentItem?.id, "winner")
        XCTAssertTrue(f.audio.testableIsLoadingNewEpisode)
        XCTAssertTrue(f.audio.isBuffering)
        XCTAssertEqual(f.audio.queue.map(\.id), ["b", "c"])
        XCTAssertEqual(f.lease.counts, [1, 1])
        await f.resolver.release(winner.audioUrl)
        await newer.value
        f.cleanUp()
    }

    func test_successAndExpiredAssertionConsumeOnlyTheAdoptedItemAndReleaseOnce() async throws {
        for expires in [false, true] {
            let f = try await Fixture(held: [2])
            await f.session.waitForCall(1)
            f.readyToFinish()
            let transition = try XCTUnwrap(f.audio.testableDeliverEndOfItem())
            await f.session.waitForCall(2)
            if expires { f.lease.expire() }
            await f.session.release(2)
            await transition.value
            XCTAssertEqual(f.audio.currentItem?.id, "b")
            XCTAssertEqual(f.audio.queue.map(\.id), ["c"])
            XCTAssertGreaterThanOrEqual(f.audio.testableEngineStartCount, 1)
            XCTAssertFalse(f.audio.testableIsAdvancingQueue)
            XCTAssertFalse(f.audio.testableIsLoadingNewEpisode)
            XCTAssertEqual(f.lease.counts, [1, 1])
            f.cleanUp()
        }
    }

    func test_explicitResumeAfterPausingPendingSelectionLoadsSelectedEpisode() async throws {
        for boundary in ["activation", "resolution"] {
            let f = try await Fixture(held: boundary == "activation" ? [2] : [])
            let oldMedia = try PlayableAudioFixture()
            defer { oldMedia.cleanUp() }
            await f.session.waitForCall(1)
            var oldItem = f.item("a")
            oldItem.localFileUrl = oldMedia.url
            await f.audio.playEpisode(oldItem, autoPlay: false)
            let next = f.item("b", streamed: boundary == "resolution")
            if boundary == "resolution" {
                await f.resolver.hold(next.audioUrl)
                await f.resolver.stub(next.audioUrl, resolvesTo: f.media.url.absoluteString)
            }
            let pending = Task { await f.audio.playEpisode(next) }
            if boundary == "activation" { await f.session.waitForCall(2) }
            else { await f.resolver.waitUntilHolding(next.audioUrl) }
            f.audio.pause()
            if boundary == "activation" { await f.session.release(2) }
            else { await f.resolver.release(next.audioUrl, keepHolding: false) }
            await pending.value
            XCTAssertEqual(f.audio.currentItem?.id, "b")
            XCTAssertEqual(f.audio.testableEngineStartCount, 0, boundary)
            // Resume must bootstrap B, never start the engine's old A item.
            let resumed = expectation(description: "selected B adopted after explicit resume")
            f.audio.onItemChanged = { item in if item?.id == "b" { resumed.fulfill() } }
            f.audio.play()
            await fulfillment(of: [resumed], timeout: 5)
            XCTAssertEqual(f.audio.testablePlayerItemUrl, f.media.url)
            XCTAssertTrue(f.audio.wantsPlaybackForTest)
            XCTAssertGreaterThanOrEqual(f.audio.testableEngineStartCount, 1)
            f.cleanUp()
        }
    }

    /// A queue edit during either activation wait (the advance's own, then the load's) must not
    /// stop playback (xsurface-3). It used to: both waits fenced on `queue.first == b`, so a head
    /// change or a removal abandoned the advance with the engine empty and nothing logged.
    ///
    /// Outer wait: `b` has not been adopted, so the advance goes to whoever is first now.
    /// Inner wait: `b` is the loaded episode and the edit cannot unseat it.
    func test_queueEditsDuringBothActivationWaitsNeverStopPlayback() async throws {
        let rows: [(boundary: Int, removesB: Bool, playing: String, remaining: [String])] = [
            (2, false, "c", ["b"]),   // c moved to the top: c is first now
            (2, true, "c", []),       // b removed: c is first now
            (3, false, "b", ["c"]),   // c moved to the top of what remains: b still plays
            (3, true, "b", ["c"]),    // b removed while loading: b still plays
        ]
        for row in rows {
            let f = try await Fixture(held: [row.boundary])
            await f.session.waitForCall(1)
            f.readyToFinish()
            let transition = try XCTUnwrap(f.audio.testableDeliverEndOfItem())
            await f.session.waitForCall(row.boundary)
            if row.removesB { f.audio.removeFromQueue(f.item("b")) }
            else { f.audio.moveToTop(f.item("c")) }
            await f.session.release(row.boundary)
            await transition.value
            let label = "boundary \(row.boundary), removes b: \(row.removesB)"
            XCTAssertEqual(f.audio.currentItem?.id, row.playing, label)
            XCTAssertEqual(f.audio.queue.map(\.id), row.remaining, label)
            XCTAssertGreaterThanOrEqual(f.audio.testableEngineStartCount, 1, "the edit silenced playback: \(label)")
            XCTAssertFalse(f.audio.testableIsAdvancingQueue, label)
            XCTAssertFalse(f.audio.testableIsLoadingNewEpisode, label)
            XCTAssertEqual(f.lease.counts, [1, 1], label)
            f.cleanUp()
        }
    }

    func test_explicitSkipRetainsOwnershipBeforeTaskEntryAndPreservesPausedLoads() async throws {
        for action in ["pause", "stop", "paused-skip", "playing-skip"] {
            let f = try await Fixture(held: [])
            await f.session.waitForCall(1)
            f.readyToFinish()
            let finished = expectation(description: "skip task released its assertion")
            f.lease.expectEnd(finished)
            f.audio.skipToNext(autoPlay: action != "paused-skip")
            // Same MainActor turn: invalidation happens before the scheduled task enters.
            if action == "pause" { f.audio.pause() }
            if action == "stop" { f.audio.stop() }
            await fulfillment(of: [finished], timeout: 5)
            if action == "pause" || action == "stop" {
                XCTAssertEqual(f.audio.queue.map(\.id), ["b", "c"])
                XCTAssertEqual(f.audio.currentItem?.id, action == "stop" ? nil : "a")
                XCTAssertEqual(f.audio.testableEngineStartCount, 0)
            } else {
                XCTAssertEqual(f.audio.queue.map(\.id), ["c"])
                XCTAssertEqual(f.audio.currentItem?.id, "b")
                XCTAssertEqual(f.audio.wantsPlaybackForTest, action == "playing-skip")
                if action == "paused-skip" { XCTAssertEqual(f.audio.testableEngineStartCount, 0) }
                else { XCTAssertGreaterThanOrEqual(f.audio.testableEngineStartCount, 1) }
            }
            XCTAssertFalse(f.audio.testableIsAdvancingQueue)
            XCTAssertFalse(f.audio.testableIsLoadingNewEpisode)
            XCTAssertEqual(f.lease.counts, [1, 1])
            f.cleanUp()
        }
    }

    func test_remotePausedLoadStillAdoptsWithoutActivatingOrStarting() async throws {
        let f = try await Fixture(held: [])
        await f.session.waitForCall(1)
        f.audio.appendToQueue([f.item("b"), f.item("c")])
        await f.audio.playEpisode(f.item("b"), autoPlay: false)
        let calls = await f.session.count()
        XCTAssertEqual(calls, 1, "only init's configure ran; the remote handoff must not activate")
        XCTAssertEqual(f.audio.currentItem?.id, "b")
        XCTAssertEqual(f.audio.queue.map(\.id), ["c"])
        XCTAssertEqual(f.audio.testableEngineStartCount, 0)
        XCTAssertFalse(f.audio.wantsPlaybackForTest)
        f.cleanUp()
    }
}
#endif
