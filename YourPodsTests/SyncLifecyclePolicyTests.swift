import XCTest
@testable import YourPods

/// Tests for `SyncLifecyclePolicy` — the runtime decision of which iOS
/// suspension-defense behaviors apply.
///
/// Root cause ("Mac stays stale"): the `.background` scenePhase handler cancels
/// all in-flight sync to satisfy the 0xDEAD10CC / 0x8BADF00D defenses. On a real
/// iOS device that is correct — `.background` is the last beat before the process
/// is suspended, and a SQLite write straddling suspension (or a heavy save that
/// blocks the 5s termination watchdog) is killed.
///
/// The SAME binary runs as a "Designed for iPad" app on Apple Silicon Macs, where
/// `scenePhase` flips to `.background` whenever the window merely loses key focus
/// (e.g. the user switching to a browser to confirm a sync landed). macOS never
/// suspension-kills a process for a held SQLite lock — it App-Naps / petrifies and
/// resumes — so cancelling there is all cost: the LATE playback-reconcile step
/// never runs and the Mac never ingests server now-playing / queue.
final class SyncLifecyclePolicyTests: XCTestCase {

    func test_cancelsInFlightSyncOnBackground_trueOnIOSDevice() {
        // Real iOS hardware: .background precedes suspension — MUST cancel.
        XCTAssertTrue(
            SyncLifecyclePolicy.cancelsInFlightSyncOnBackground(platform: .iOS),
            "On a real iOS device, .background precedes suspension — in-flight sync must be cancelled to avoid 0xDEAD10CC / 0x8BADF00D."
        )
    }

    func test_cancelsInFlightSyncOnBackground_falseOnIOSAppOnMac() {
        // iOS-app-on-Mac: .background is just focus loss, no suspension kill.
        XCTAssertFalse(
            SyncLifecyclePolicy.cancelsInFlightSyncOnBackground(platform: .iOSAppOnMac),
            "On the iOS-app-on-Mac, cancelling on focus-loss starves the late reconcile step — the Mac stays stale."
        )
    }

    // MARK: - Foreground sync debounce (cross-device handoff freshness)
    //
    // Root cause (pull side): the `.active` foreground sync is debounced 5 minutes,
    // sized for the iPhone's app-open cadence. On the iOS-app-on-Mac, `.active`
    // fires on every window refocus, so switching iPhone → Mac inside 5 min is
    // silently suppressed and the Mac never pulls the iPhone's just-changed state.

    func test_foregroundSyncDebounceInterval_iOSDevice_isFiveMinutes() {
        XCTAssertEqual(
            SyncLifecyclePolicy.foregroundSyncDebounceInterval(platform: .iOS),
            5 * 60,
            accuracy: 0.001,
            "Real iOS devices debounce foreground sync at the app-open cadence (5 min)."
        )
    }

    /// The Mac's full foreground sync used to be debounced at 2s, and `.active` fires
    /// on every window refocus — so every Cmd-Tab ran a whole sync cycle (subs, feeds,
    /// actions, stats, queue). Server logs showed Macs running full syncs every few
    /// seconds. The full sync now waits at least a minute.
    func test_foregroundSyncDebounceInterval_iOSAppOnMac_isAtLeastAMinute() {
        XCTAssertGreaterThanOrEqual(
            SyncLifecyclePolicy.foregroundSyncDebounceInterval(platform: .iOSAppOnMac), 60,
            "A window refocus must not run a full sync cycle more than once a minute."
        )
    }

    func test_shouldPerformForegroundSync_onMac_debouncesARefocusWithinAMinute() {
        let bg = BackgroundRefreshService()
        let last = Date(timeIntervalSinceReferenceDate: 1000)
        bg.lastForegroundSyncDate = last
        XCTAssertFalse(
            bg.shouldPerformForegroundSync(platform: .iOSAppOnMac, now: last.addingTimeInterval(30)),
            "30s after a full sync, a Mac refocus must not start another full sync."
        )
        XCTAssertTrue(
            bg.shouldPerformForegroundSync(platform: .iOSAppOnMac, now: last.addingTimeInterval(61)),
            "Past the debounce the Mac syncs on refocus as before."
        )
    }

    func test_shouldPerformForegroundSync_oniOS_debouncesWithinFiveMinutes() {
        let bg = BackgroundRefreshService()
        let last = Date(timeIntervalSinceReferenceDate: 1000)
        bg.lastForegroundSyncDate = last
        let now = last.addingTimeInterval(30)
        XCTAssertFalse(
            bg.shouldPerformForegroundSync(platform: .iOS, now: now),
            "On a real iOS device, foregrounding 30s after the last sync stays debounced (app-open cadence)."
        )
    }

    // MARK: - Mac refocus: now-playing handoff pull
    //
    // The 2s debounce existed for one reason: switching iPhone → Mac must pull the
    // iPhone's just-changed now-playing ("Mac stays stale"). That survives the longer
    // full-sync debounce as a single GET /playback/current on a refocus the full sync
    // skipped.

    func test_nowPlayingPull_onMac_runsOnARefocusTheFullSyncSkipped() {
        let bg = BackgroundRefreshService()
        let last = Date(timeIntervalSinceReferenceDate: 1000)
        bg.lastForegroundSyncDate = last
        XCTAssertTrue(
            bg.shouldPerformNowPlayingRefocusPull(platform: .iOSAppOnMac, now: last.addingTimeInterval(30)),
            "Switching to the Mac 30s after its last sync must still adopt the iPhone's now-playing."
        )
    }

    func test_nowPlayingPull_onMac_coalescesDuplicateFocusEvents() {
        let bg = BackgroundRefreshService()
        let last = Date(timeIntervalSinceReferenceDate: 1000)
        bg.lastForegroundSyncDate = last
        bg.lastNowPlayingRefocusPullDate = last.addingTimeInterval(30)
        XCTAssertFalse(
            bg.shouldPerformNowPlayingRefocusPull(platform: .iOSAppOnMac, now: last.addingTimeInterval(30.5)),
            "Two .active events within the coalescing window produce a single pull."
        )
        XCTAssertTrue(
            bg.shouldPerformNowPlayingRefocusPull(platform: .iOSAppOnMac, now: last.addingTimeInterval(40)),
            "A later refocus pulls again."
        )
    }

    func test_nowPlayingPull_neverOniOS_andNeverWhenTheFullSyncRuns() {
        let bg = BackgroundRefreshService()
        let last = Date(timeIntervalSinceReferenceDate: 1000)
        bg.lastForegroundSyncDate = last
        XCTAssertFalse(
            bg.shouldPerformNowPlayingRefocusPull(platform: .iOS, now: last.addingTimeInterval(30)),
            "iOS .active is app-open; the 5-minute full-sync debounce is the whole policy there."
        )
        XCTAssertFalse(
            bg.shouldPerformNowPlayingRefocusPull(platform: .iOSAppOnMac, now: last.addingTimeInterval(61)),
            "When the full sync runs it reconciles now-playing itself — no second pull."
        )
        bg.lastForegroundSyncDate = nil
        XCTAssertFalse(
            bg.shouldPerformNowPlayingRefocusPull(platform: .iOSAppOnMac, now: last),
            "A first launch runs the full sync, not the pull."
        )
    }

    func test_shouldPerformForegroundSync_returnsTrueWhenNeverSynced() {
        let bg = BackgroundRefreshService()
        bg.lastForegroundSyncDate = nil
        XCTAssertTrue(
            bg.shouldPerformForegroundSync(platform: .iOSAppOnMac),
            "A fresh launch (no prior sync) always syncs, on Mac and iOS alike."
        )
        XCTAssertTrue(
            bg.shouldPerformForegroundSync(platform: .iOS),
            "A fresh launch (no prior sync) always syncs, on Mac and iOS alike."
        )
    }

    // MARK: - Warm-open played-state pull (iPhone and iPad)

    /// Reopening the app inside the 5-minute full-sync debounce pulled nothing at all, so
    /// an episode finished on another device stayed in Up Next until the next full sync.
    /// A warm open now makes one incremental played-state pull — never on the
    /// iOS-app-on-Mac (it has its own refocus pull), never when the full sync is due (it
    /// pulls itself), never alongside another pull, and at most once a minute.
    func test_playedStatePull_policy() {
        let now = Date()
        let rows: [(name: String, platform: SyncPlatform, due: Bool, client: Bool, pipeline: Bool, launch: Bool, last: Date?, expected: Bool)] = [
            ("a warm open inside the debounce", .iOS, false, true, false, false, nil, true),
            ("a minute after the last warm-open pull", .iOS, false, true, false, false, now.addingTimeInterval(-60), true),
            ("the iOS app on a Mac", .iOSAppOnMac, false, true, false, false, nil, false),
            ("the native Mac app", .mac, false, true, false, false, nil, false),
            ("the full sync is due", .iOS, true, true, false, false, nil, false),
            ("Vault: no sync client", .iOS, false, false, false, false, nil, false),
            ("a second warm open within the minute", .iOS, false, true, false, false, now.addingTimeInterval(-30), false),
            ("a full sync in flight", .iOS, false, true, true, false, nil, false),
            ("the launch pull in flight", .iOS, false, true, false, true, nil, false),
        ]
        for row in rows {
            XCTAssertEqual(
                SyncLifecyclePolicy.shouldPerformPlayedStatePull(
                    platform: row.platform, fullSyncDue: row.due, hasSyncClient: row.client,
                    pipelineInFlight: row.pipeline, launchPullInFlight: row.launch,
                    lastStartedAt: row.last, now: now),
                row.expected, row.name)
        }
    }

    // MARK: - Warm-open now-playing pull (iPhone and iPad)

    /// Phone, then the web for three minutes, then the phone again: inside the 5-minute debounce the warm open pulled played
    /// state only, so the phone showed its own stale place until the next full sync. It now also reconciles now-playing (one
    /// `GET /playback/current`) on its own 2-second coalesce, apart from the played-state pull's minute. Never on a Mac, whose
    /// refocus has its own pull; never when the full sync is due, which reconciles itself; never alongside a full sync, the
    /// launch pull or a warm-open read already out, each of which reads now-playing.
    func test_warmOpenNowPlayingPull_policy() {
        let now = Date()
        let rows: [(name: String, platform: SyncPlatform, due: Bool, client: Bool, pipeline: Bool, launch: Bool,
                    reading: Bool, last: Date?, expected: Bool)] = [
            ("a warm open inside the debounce", .iOS, false, true, false, false, false, nil, true),
            ("past the coalesce window", .iOS, false, true, false, false, false, now.addingTimeInterval(-2), true),
            ("a burst: a second open within the coalesce window", .iOS, false, true, false, false, false,
             now.addingTimeInterval(-1), false),
            ("the full sync is due: it reconciles itself", .iOS, true, true, false, false, false, nil, false),
            ("Vault: no sync client", .iOS, false, false, false, false, false, nil, false),
            ("a full sync in flight", .iOS, false, true, true, false, false, nil, false),
            ("the launch pull in flight", .iOS, false, true, false, true, false, nil, false),
            ("a warm-open read already out", .iOS, false, true, false, false, true, nil, false),
            ("the iOS app on a Mac: its refocus pull", .iOSAppOnMac, false, true, false, false, false, nil, false),
            ("the native Mac app: its refocus pull", .mac, false, true, false, false, false, nil, false),
        ]
        for row in rows {
            XCTAssertEqual(
                SyncLifecyclePolicy.shouldPerformWarmOpenNowPlayingPull(
                    platform: row.platform, fullSyncDue: row.due, hasSyncClient: row.client,
                    pipelineInFlight: row.pipeline, launchPullInFlight: row.launch, reconcileInFlight: row.reading,
                    lastStartedAt: row.last, now: now),
                row.expected, row.name)
        }
    }

    /// The warm open stamps each pull it starts before it returns. The `.active` handler decides one event after another on
    /// the main actor, so a burst of opens makes one request of each kind. A bare service has no player, so its task does
    /// nothing.
    @MainActor
    func test_startWarmOpenPull_stampsEachPullItStarts_beforeItReturns() async {
        let now = Date(timeIntervalSinceReferenceDate: 10_000)
        let rows: [(name: String, playedState: Bool, nowPlaying: Bool)] = [
            ("both pulls", true, true),
            ("the reconcile alone, inside the played-state minute", false, true),
            ("the played-state pull alone, a now-playing read already out", true, false),
        ]
        for row in rows {
            let bg = BackgroundRefreshService()
            let task = bg.startWarmOpenPull(playedState: row.playedState, nowPlaying: row.nowPlaying, now: now)
            XCTAssertEqual(bg.lastPlayedStatePullStartedAt, row.playedState ? now : nil, "[\(row.name)] the played-state stamp")
            XCTAssertEqual(bg.lastWarmOpenNowPlayingPullStartedAt, row.nowPlaying ? now : nil, "[\(row.name)] the now-playing stamp")
            await task.value
        }
    }

    // MARK: - Per platform

    /// The native Mac app is never suspended and comes forward on NSApplication activation:
    /// it behaves like the iOS app on a Mac, never like an iPhone.
    func test_policy_perPlatform() {
        let rows: [(platform: SyncPlatform, cancels: Bool, debounce: TimeInterval)] = [
            (.iOS, true, 5 * 60),
            (.iOSAppOnMac, false, 60),
            (.mac, false, 60),
        ]
        XCTAssertEqual(rows.map(\.platform), SyncPlatform.allCases, "one row per platform")
        for row in rows {
            XCTAssertEqual(SyncLifecyclePolicy.cancelsInFlightSyncOnBackground(platform: row.platform),
                           row.cancels, "\(row.platform)")
            XCTAssertEqual(SyncLifecyclePolicy.foregroundSyncDebounceInterval(platform: row.platform),
                           row.debounce, accuracy: 0.001, "\(row.platform)")
        }
    }

    /// One decision for coming forward on every platform: the full sync when it's due;
    /// otherwise a Mac's now-playing pull, coalesced; otherwise an iPhone's warm-open pulls.
    /// A bare service has no sync client, so the iPhone rows here end in .none;
    /// `PlayedStatePullTests.test_foregroundAction_warmOpen_decidesEachPullOnItsOwnInterval`
    /// covers that arm with one.
    @MainActor
    func test_foregroundAction_perPlatformAndDebounceState() {
        let now = Date(timeIntervalSinceReferenceDate: 10_000)
        let rows: [(name: String, platform: SyncPlatform, sinceSync: TimeInterval?, sincePull: TimeInterval?,
                    expected: ForegroundSyncAction)] = [
            ("Mac, first activation", .mac, nil, nil, .fullSync),
            ("Mac, 30s after a full sync", .mac, 30, nil, .nowPlayingPull),
            ("Mac, a duplicate focus event 1s after the pull", .mac, 30, 1, .none),
            ("Mac, 3s after the pull", .mac, 30, 3, .nowPlayingPull),
            ("Mac, past the minute", .mac, 61, nil, .fullSync),
            ("iOS app on a Mac, 30s after a full sync", .iOSAppOnMac, 30, nil, .nowPlayingPull),
            ("iPhone, first open", .iOS, nil, nil, .fullSync),
            ("iPhone, 30s after a full sync, no sync client", .iOS, 30, nil, .none),
            ("iPhone, past five minutes", .iOS, 301, nil, .fullSync),
        ]
        for row in rows {
            let bg = BackgroundRefreshService()
            bg.lastForegroundSyncDate = row.sinceSync.map { now.addingTimeInterval(-$0) }
            bg.lastNowPlayingRefocusPullDate = row.sincePull.map { now.addingTimeInterval(-$0) }
            XCTAssertEqual(bg.foregroundAction(platform: row.platform, now: now), row.expected, row.name)
        }
    }

    func test_current_onTheIOSSimulator_isIOS() {
        XCTAssertEqual(SyncPlatform.current, .iOS)
    }

    // MARK: - A Mac test host launches signed out

    /// A Mac test host launches signed out; nothing else does.
    func test_attachesSyncProfileAtLaunch_exceptInAMacTestHost() {
        let rows: [(platform: SyncPlatform, isTestHost: Bool, attaches: Bool)] = [
            (.iOS, false, true),
            (.iOS, true, true),
            (.iOSAppOnMac, false, true),
            (.iOSAppOnMac, true, true),
            (.mac, false, true),
            (.mac, true, false),
        ]
        for row in rows {
            XCTAssertEqual(SyncLifecyclePolicy.attachesSyncProfileAtLaunch(platform: row.platform, isTestHost: row.isTestHost),
                           row.attaches, "\(row.platform), test host \(row.isTestHost)")
        }
    }

    /// The decision is made once in `init`, and carried out twice: the profile attach, and the
    /// startup apply of persisted episode actions. The apply is a store write whose completion
    /// rule depends on the client (`completionIsServerAuthoritative` is `syncClient is
    /// YourPodsProClient`), so a signed-out Mac test host would run the no-client rule over a
    /// Pro account's action map, in the developer's real store. Pins that both follow the one value.
    func test_startupTask_skipsTheStartupApply_whenLaunchDoesNotAttachTheProfile() throws {
        var root = URL(fileURLWithPath: #filePath)
        root.deleteLastPathComponent()
        root.deleteLastPathComponent()
        let source = try String(contentsOf: root.appendingPathComponent("YourPods/YourPods/YourPodsApp.swift"), encoding: .utf8)

        let decide = try XCTUnwrap(source.range(of: "attachesSyncProfile = SyncLifecyclePolicy.attachesSyncProfileAtLaunch("),
                                   "init decides once, from the policy")
        let attach = try XCTUnwrap(source.range(of: "if attachesSyncProfile, let activeId = settings.activeProfileId,"),
                                   "the profile attach follows the decision")
        XCTAssertLessThan(decide.lowerBound, attach.lowerBound, "decided before it is used")

        let call = try XCTUnwrap(source.range(of: "await performStartupSave()"), "the startup task applies persisted actions")
        let task = try XCTUnwrap(source.range(of: ".task {", options: .backwards, range: source.startIndex..<call.lowerBound),
                                 "the apply is in a .task")
        let before = source[task.upperBound..<call.lowerBound]
        let guarded = try XCTUnwrap(before.range(of: "if attachesSyncProfile {", options: .backwards),
                                    "the apply sits behind the decision")
        XCTAssertFalse(before[guarded.upperBound...].contains("}"),
                       "the call is directly inside the guarded branch, not after it")

        let after = String(source[call.upperBound...].prefix(400))
        XCTAssertTrue(after.contains("} else {"), "the skip is the else arm")
        XCTAssertTrue(after.contains("⟦mac-sync⟧ test host: skipping the startup apply of persisted episode actions"),
                      "the skip is logged")
    }

    /// The policy is tested directly above; this pins that the app's `.active` handler
    /// actually carries it out. A direct-call test proves the rule, not that anything
    /// invokes it. The handler decides once (`foregroundAction`) and runs one arm per
    /// action, so the order of the arms lives in the policy, not in the handler.
    ///
    /// The warm-open pull runs inside an owned assertion without blocking the handler.
    func test_activeHandler_carriesOutTheSharedForegroundAction() throws {
        var root = URL(fileURLWithPath: #filePath)
        root.deleteLastPathComponent()
        root.deleteLastPathComponent()
        let source = try String(contentsOf: root.appendingPathComponent("YourPods/YourPods/YourPodsApp.swift"), encoding: .utf8)
        let handlerStart = try XCTUnwrap(source.range(of: "if newPhase == .active {"))
        let handlerEnd = try XCTUnwrap(source.range(of: "if newPhase == .background {", range: handlerStart.upperBound..<source.endIndex))
        let handler = String(source[handlerStart.upperBound..<handlerEnd.lowerBound])

        let decide = try XCTUnwrap(handler.range(of: "let action = bgService.foregroundAction(platform: platform)"), "the handler decides once")
        let full = try XCTUnwrap(handler.range(of: "case .fullSync:"), "the full-sync arm")
        let mac = try XCTUnwrap(handler.range(of: "case .nowPlayingPull:"), "the Mac refocus arm")
        let warm = try XCTUnwrap(handler.range(of: "case .warmOpenPull(let playedState, let nowPlaying):"), "the warm-open arm")
        XCTAssertLessThan(decide.lowerBound, full.lowerBound)
        // The slices below are invalid, and trap, if the arms are reordered: assert the
        // order and stop, so a reorder is a failed assertion and not a wedged test run.
        XCTAssertLessThan(full.lowerBound, mac.lowerBound, "the full-sync arm precedes the Mac refocus arm")
        XCTAssertLessThan(mac.lowerBound, warm.lowerBound, "the Mac refocus arm precedes the warm-open arm")
        guard full.upperBound <= mac.lowerBound, mac.upperBound <= warm.lowerBound else { return }
        XCTAssertTrue(handler[full.upperBound..<mac.lowerBound].contains("await bgService.performForegroundSync()"),
                      "the full-sync arm runs the foreground sync")
        XCTAssertTrue(handler[mac.upperBound..<warm.lowerBound].contains("reconcileNowPlayingWithServer()"),
                      "the Mac arm pulls now-playing")

        let armEnd = try XCTUnwrap(handler.range(of: "case .none:", range: warm.upperBound..<handler.endIndex), "the arm ends")
        let arm = String(handler[warm.upperBound..<armEnd.lowerBound])
        let owner = try XCTUnwrap(arm.range(of: "foregroundSyncRun = LifecycleBackgroundRun.start"))
        let start = try XCTUnwrap(arm.range(of: "let pull = bgService.startWarmOpenPull(playedState: playedState, nowPlaying: nowPlaying)"))
        XCTAssertLessThan(owner.lowerBound, start.lowerBound)
        XCTAssertTrue(arm.contains("name: \"warm-open-pull\""))
        XCTAssertTrue(arm.contains("withTaskCancellationHandler"))
        XCTAssertTrue(arm.contains("pull.cancel()"))
        XCTAssertTrue(arm.contains("await pull.value"))
        XCTAssertFalse(arm.contains("refreshPlayedStateFromServer()"), "the pulls run in the warm open, not in the handler")
    }

    /// Replacing a warm-open run cancels the prior owner before starting the next.
    func test_warmOpenArm_cancelsThePreviousTask_beforeHoldingTheNewPull() throws {
        var root = URL(fileURLWithPath: #filePath)
        root.deleteLastPathComponent()
        root.deleteLastPathComponent()
        let source = try String(contentsOf: root.appendingPathComponent("YourPods/YourPods/YourPodsApp.swift"), encoding: .utf8)
        let warm = try XCTUnwrap(source.range(of: "case .warmOpenPull(let playedState, let nowPlaying):"), "the warm-open arm")
        let armEnd = try XCTUnwrap(source.range(of: "case .none:", range: warm.upperBound..<source.endIndex), "the arm ends")
        let arm = String(source[warm.upperBound..<armEnd.lowerBound])
        let held = try XCTUnwrap(arm.range(of: "foregroundSyncRun = LifecycleBackgroundRun.start"), "the arm holds the new run")
        let cancel = try XCTUnwrap(arm.range(of: "foregroundSyncRun?.cancel()"),
                                   "the arm cancels the task it held before (only .background cancelled it, so a second warm open orphaned the first)")
        XCTAssertLessThan(cancel.lowerBound, held.lowerBound, "cancelled before the new pull takes its place")
    }
}
