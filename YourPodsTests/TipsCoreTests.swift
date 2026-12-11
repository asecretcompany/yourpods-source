import XCTest
@testable import YourPods

/// The contextual-tips core: the pure types every tip decision is made from, and the three device-local flags behind them.
/// None of this imports TipKit. What is pinned here is what fails silently in the field: a gate that opens in a car, a
/// two-day cap that never retires, a "has used this" signal that is true for someone who never touched the feature, and a
/// flag that follows the listener across a profile switch.
final class TipsCoreTests: XCTestCase {

    private var suiteName: String!
    private var defaults: UserDefaults!

    override func setUp() {
        super.setUp()
        suiteName = "TipsCoreTests-\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suiteName)
    }

    override func tearDown() {
        defaults.removePersistentDomain(forName: suiteName)
        super.tearDown()
    }

    private func manager() -> SettingsManager { SettingsManager(defaults: defaults) }

    // MARK: - Gate

    func test_gate_isOpenOnlyWhenEnabledOnboardedAndNoCarPlay() {
        let rows: [(TipsGateInputs, Bool)] = [
            (.init(tipsEnabled: true,  onboardingComplete: true,  carPlayConnected: false), true),
            (.init(tipsEnabled: false, onboardingComplete: true,  carPlayConnected: false), false),
            (.init(tipsEnabled: true,  onboardingComplete: false, carPlayConnected: false), false),
            (.init(tipsEnabled: true,  onboardingComplete: true,  carPlayConnected: true),  false)]
        for (inputs, open) in rows { XCTAssertEqual(inputs.isOpen, open, "\(inputs)") }
    }

    // MARK: - Launch mode

    func test_launchMode_resolve() {
        let rows: [([String], Bool, TipsLaunchMode)] = [
            ([], false, .normal),
            ([], true, .unconfigured),
            (["-YourPodsTips", "hidden"], false, .hidden),
            (["-YourPodsTips", "immediate"], true, .immediate),
            (["-YourPodsTips", "hidden"], true, .hidden),                     // an explicit argument wins in a test host
            (["-YourPodsTips", "bogus"], false, .normal),
            (["-YourPodsTips", "bogus"], true, .unconfigured),                // an unreadable argument is no argument
            (["-YourPodsTips"], false, .normal),                              // trailing flag with no value
            (["-YourPodsTips"], true, .unconfigured),
            (["YourPods", "-AppleLanguages", "(de)", "-YourPodsTips", "immediate"], false, .immediate)]
        for (args, testHost, mode) in rows {
            XCTAssertEqual(TipsLaunchMode.resolve(arguments: args, isTestHost: testHost), mode, "\(args) testHost=\(testHost)")
        }
    }

    // MARK: - Showing ledger

    func test_ledger_retiresOnlyAfterTwoDistinctDaysAndNotOnTheSecondDay() {
        let one = TipShowingLedger.empty.recording(tipID: "a", day: "d1")
        let two = one.recording(tipID: "a", day: "d1").recording(tipID: "a", day: "d2")
        let rows: [(TipShowingLedger, String, Bool)] = [
            (.empty, "d1", false), (one, "d1", false), (one, "d2", false),
            (two, "d2", false), (two, "d3", true),
            (TipShowingLedger.empty.recording(tipID: "b", day: "d1").recording(tipID: "b", day: "d2"), "d3", false)]
        for (ledger, today, retire) in rows { XCTAssertEqual(ledger.shouldRetire(tipID: "a", today: today), retire, "\(today)") }
        XCTAssertTrue(two.recording(tipID: "b", day: "d2").anyOtherTipShown(on: "d2", except: "a"))
        XCTAssertFalse(two.anyOtherTipShown(on: "d2", except: "a"))
    }

    func test_ledger_EDGE_recordingTheSameDayAgainIsNotASecondDay() {
        var ledger = TipShowingLedger.empty
        for _ in 0..<5 { ledger = ledger.recording(tipID: "a", day: "d1") }
        XCTAssertFalse(ledger.shouldRetire(tipID: "a", today: "d2"), "five showings on one day are one day")
        XCTAssertTrue(ledger.recording(tipID: "a", day: "d2").shouldRetire(tipID: "a", today: "d3"),
                      "control: a second distinct day is what retires it")
    }

    func test_ledger_EDGE_aTipShownOnlyTodayIsNotAnotherTip() {
        let ledger = TipShowingLedger.empty.recording(tipID: "a", day: "d1")
        let rows: [(day: String, except: String, other: Bool)] = [
            ("d1", "a", false),        // the only tip shown is the one asking
            ("d1", "b", true),         // a different tip asks: a showed today
            ("d2", "b", false)]        // nothing showed that day
        for row in rows {
            XCTAssertEqual(ledger.anyOtherTipShown(on: row.day, except: row.except), row.other, "\(row)")
        }
    }

    func test_ledger_roundTripsThroughJSON() throws {
        let ledger = TipShowingLedger.empty
            .recording(tipID: "a", day: "2026-11-30").recording(tipID: "a", day: "2026-12-01")
            .recording(tipID: "b", day: "2026-11-30")
        XCTAssertNotEqual(ledger, TipShowingLedger.empty, "precondition: recording changes the ledger")
        let data = try JSONEncoder().encode(ledger)
        XCTAssertEqual(try JSONDecoder().decode(TipShowingLedger.self, from: data), ledger)
    }

    /// The stored shape, written out. A round trip cannot catch a renamed property: the new name would encode and decode
    /// itself, and every listener's ledger already on disk would read as empty.
    func test_ledger_decodesTheStoredBlob() throws {
        let blob = #"{"days":{"tips.a":["2026-11-30","2026-12-01"],"tips.b":["2026-11-30"]}}"#
        let expected = TipShowingLedger.empty
            .recording(tipID: "tips.a", day: "2026-11-30").recording(tipID: "tips.a", day: "2026-12-01")
            .recording(tipID: "tips.b", day: "2026-11-30")
        XCTAssertEqual(try JSONDecoder().decode(TipShowingLedger.self, from: Data(blob.utf8)), expected)
        defaults.set(Data(blob.utf8), forKey: "tipShowingLedger")
        XCTAssertEqual(manager().tipShowingLedger, expected, "SettingsManager reads the same blob under the same key")
    }

    // MARK: - Placement

    func test_placement_inlineOnlyWhereTheToolbarCanCollapse() {
        XCTAssertEqual(TipPlacement.forCollapsibleToolbarItem(toolbarCanCollapse: true), .inline)
        XCTAssertEqual(TipPlacement.forCollapsibleToolbarItem(toolbarCanCollapse: false), .popover)
    }

    func test_placement_toolbarCanCollapse_isTrueOnlyOnIOS27AndLater() {
        #if os(iOS)
        let expected = ProcessInfo.processInfo.isOperatingSystemAtLeast(
            OperatingSystemVersion(majorVersion: 27, minorVersion: 0, patchVersion: 0))
        #else
        let expected = false      // `#available(iOS 27, *)` is true on macOS through the wildcard; the Mac toolbar does not collapse
        #endif
        XCTAssertEqual(TipPlacement.toolbarCanCollapse, expected)
    }

    // MARK: - Day key

    func test_tipDay_usesTheGivenCalendar() {
        func calendar(_ zone: String) -> Calendar {
            var c = Calendar(identifier: .gregorian)
            c.timeZone = TimeZone(identifier: zone)!
            return c
        }
        func date(_ iso: String) -> Date { ISO8601DateFormatter().date(from: iso)! }
        let rows: [(String, String, String)] = [
            ("2026-11-30T23:30:00Z", "UTC", "2026-11-30"),
            ("2026-11-30T23:30:00Z", "Pacific/Auckland", "2026-12-01"),
            ("2026-03-05T08:00:00Z", "UTC", "2026-03-05"),                    // zero-padded month and day
            ("2026-12-01T03:00:00Z", "America/Los_Angeles", "2026-11-30")]
        for (iso, zone, key) in rows {
            XCTAssertEqual(TipDay.key(for: date(iso), calendar: calendar(zone)), key, "\(iso) in \(zone)")
        }
    }

    // MARK: - Settings usage

    private func s(_ edit: (inout PodcastSettings) -> Void) -> PodcastSettings {
        var v = PodcastSettings()
        edit(&v)
        return v
    }

    func test_showSettingsUsage_flagsEachOverrideKind() {
        let rows: [(PodcastSettings?, skip: Bool, speed: Bool, sound: Bool, any: Bool)] = [
            (nil, false, false, false, false),
            (s { $0.skipForwardSeconds = 30 }, true, false, false, true),
            (s { $0.skipBackwardSeconds = 15 }, true, false, false, true),
            (s { $0.playbackSpeed = 1.5 }, false, true, false, true),
            (s { $0.trimSilence = false }, false, false, true, true),     // an explicit per-show choice
            (s { $0.trimSilence = true }, false, false, true, true),
            (s { $0.volumeBoost = true }, false, false, true, true),
            (s { $0.autoQueueMode = .normal }, false, false, false, true),
            (s { $0.autoDownloadNewEpisodes = true }, false, false, false, true),
            // "All Podcasts" turns notifications on for every show, so it is no sign the listener opened a show's settings.
            (s { $0.notificationsEnabled = true }, false, false, false, false),
            (s { $0.notificationsEnabled = false }, false, false, false, false),
            (s { $0.markedPlayedBefore = .now }, false, false, false, false),
            (s { $0.skipIntroSeconds = 20 }, false, false, false, false)]
        for row in rows {
            let usage = ShowSettingsUsage([row.0])
            XCTAssertEqual([usage.hasSkipDistance, usage.hasSpeed, usage.hasSoundOption, usage.hasListeningProfileOverride],
                           [row.skip, row.speed, row.sound, row.any],
                           "\(String(describing: row.0))")
        }
    }

    func test_showSettingsUsage_aggregatesAcrossShows() {
        let rows: [([PodcastSettings?], skip: Bool, speed: Bool, sound: Bool, any: Bool)] = [
            ([], false, false, false, false),
            ([nil, nil], false, false, false, false),
            ([nil, s { $0.skipForwardSeconds = 30 }, s { $0.playbackSpeed = 1.5 }, nil], true, true, false, true),
            ([s { $0.volumeBoost = true }, s { $0.notificationsEnabled = true }], false, false, true, true),
            ([s { $0.notificationsEnabled = true }, s { $0.notificationsEnabled = true }], false, false, false, false)]
        for row in rows {
            let usage = ShowSettingsUsage(row.0)
            XCTAssertEqual([usage.hasSkipDistance, usage.hasSpeed, usage.hasSoundOption, usage.hasListeningProfileOverride],
                           [row.skip, row.speed, row.sound, row.any],
                           "\(row.0.count) shows")
        }
    }

    // MARK: - Two inline tips in one pane

    /// The second of two inline tips in one pane is added only once the first is known not to take the slot: TipKit has
    /// answered for it, and it either may not show or is held back because another tip already showed today. Deciding
    /// before drawing keeps the two from both appearing and then one vanishing.
    func test_tipSlot_secondTipWaitsWhileTheFirstMayShowAndIsNotHeldBack() {
        let rows: [(firstDisplayable: Bool?, firstHeldBack: Bool, secondMayShow: Bool)] = [
            (nil, false, false),   // TipKit has not answered for the first yet
            (nil, true, false),
            (false, false, true),  // the first may not show
            (false, true, true),
            (true, false, false),  // the first will show: it takes the slot
            (true, true, true),    // the first waits for another day, so it leaves the slot free
        ]
        for row in rows {
            XCTAssertEqual(TipSlot.secondMayShow(firstDisplayable: row.firstDisplayable, firstHeldBack: row.firstHeldBack),
                           row.secondMayShow, "first displayable \(String(describing: row.firstDisplayable)), held \(row.firstHeldBack)")
        }
    }

    func test_tipSlot_EDGE_readsTheHoldOnlyWhileTheFirstMayShow() {
        // The hold reads the showing ledger, which observes it; a first tip that may not show has nothing to wait for.
        var reads = 0
        let held: () -> Bool = { reads += 1; return false }
        _ = TipSlot.secondMayShow(firstDisplayable: nil, firstHeldBack: held())
        _ = TipSlot.secondMayShow(firstDisplayable: false, firstHeldBack: held())
        XCTAssertEqual(reads, 0)
        _ = TipSlot.secondMayShow(firstDisplayable: true, firstHeldBack: held())
        XCTAssertEqual(reads, 1)
    }

    // MARK: - The player's pair (tips 1 and 3)

    /// Tip 1's own condition, as the app works it out from what its TipKit rules read: the playing show is followed, the
    /// gate is open, TipKit has not retired it, and the skip buttons were used `TipThresholds.skipTaps` times.
    func test_perShowSkipTip_isEligible_fromWhatItsRulesRead() {
        let enough = TipThresholds.skipTaps
        let rows: [(followed: Bool, gateOpen: Bool, invalidated: Bool, skipTaps: Int, eligible: Bool)] = [
            (true, true, false, enough, true),
            (true, true, false, enough + 4, true),
            (true, true, false, enough - 1, false),   // not used enough yet
            (true, true, false, 0, false),
            (false, true, false, enough, false),      // the playing show is not followed: no settings to point at
            (true, false, false, enough, false),      // tips off, onboarding not done, or CarPlay
            (true, true, true, enough, false),        // closed, its action used, or its days spent
        ]
        for row in rows {
            XCTAssertEqual(PerShowSkipTipEligibility.isEligible(followed: row.followed, gateOpen: row.gateOpen,
                                                                invalidated: row.invalidated, skipTaps: row.skipTaps),
                           row.eligible, "\(row)")
        }
    }

    /// Whether tip 1 takes the full player's tip slot (so tip 3's row stays out). At the first player open of a launch
    /// TipKit answers false for a moment after the followed flag is written (simulator probe, iOS 27.2: still false after the
    /// write and a yield, true by 50 ms), so a false that early cannot be told from a real one. The slot is decided from the
    /// app's own verdict until TipKit has shown tip 1; TipKit's true always wins, and once TipKit has shown it, its false
    /// (closed, retired, tips off) frees the slot. A state seeded under another key (show, followed, live gate) decides
    /// nothing: the slot re-seeds.
    func test_playerTipSlot_tip1TakesTheSlot() {
        let key = PlayerTipSlotKey(show: "https://example.com/feed", followed: true, tipsLive: true)
        func state(_ verdict: Bool, _ tipKit: Bool?, shown: Bool = false, for seeded: PlayerTipSlotKey = key) -> SkipTipSlotState {
            SkipTipSlotState(key: seeded, verdict: verdict, tipKitDisplayable: tipKit, tipKitHasShownIt: shown)
        }
        let otherShow = PlayerTipSlotKey(show: "https://example.com/other", followed: true, tipsLive: true)
        let unfollowed = PlayerTipSlotKey(show: key.show, followed: false, tipsLive: true)
        let gateClosed = PlayerTipSlotKey(show: key.show, followed: true, tipsLive: false)
        let noFeed = PlayerTipSlotKey(show: nil, followed: false, tipsLive: true)
        let rows: [(name: String, state: SkipTipSlotState?, current: PlayerTipSlotKey, takes: Bool?)] = [
            ("the followed flag not written yet", nil, key, nil),
            ("seeded for the previous show", state(true, true, shown: true, for: otherShow), key, nil),
            ("seeded while the show was not followed", state(false, false, shown: true, for: unfollowed), key, nil),
            ("seeded while the gate was closed or TipKit not configured", state(false, false, for: gateClosed), key, nil),
            ("TipKit not asked yet, tip 1 due", state(true, nil), key, true),
            ("TipKit's early stale false, tip 1 due", state(true, false), key, true),
            ("TipKit shows tip 1", state(true, true, shown: true), key, true),
            ("tip 1 not due, TipKit not asked yet: tip 3 need not wait", state(false, nil), key, false),
            ("tip 1 not due, TipKit agrees", state(false, false), key, false),
            ("TipKit shows tip 1 before the app sees the third skip", state(false, true, shown: true), key, true),
            ("tip 1 closed or retired after TipKit showed it", state(true, false, shown: true), key, false),
            ("tips turned off after TipKit showed it", state(false, false, shown: true), key, false),
            ("nothing from a feed playing", state(false, nil, for: noFeed), noFeed, false),
        ]
        for row in rows {
            XCTAssertEqual(PlayerTipSlot.skipTipTakesTheSlot(row.state, current: row.current), row.takes, row.name)
        }
    }

    /// TipKit's answers fold into the state: a true is remembered, so a later false is TipKit's own change, not a stale read.
    func test_skipTipSlotState_remembersThatTipKitShowedTip1() {
        let key = PlayerTipSlotKey(show: "s", followed: true, tipsLive: true)
        var state = SkipTipSlotState(key: key, verdict: true)
        state.tipKitSaid(false, verdict: true)
        XCTAssertEqual(state, SkipTipSlotState(key: key, verdict: true, tipKitDisplayable: false, tipKitHasShownIt: false))
        state.tipKitSaid(true, verdict: true)
        XCTAssertEqual(state, SkipTipSlotState(key: key, verdict: true, tipKitDisplayable: true, tipKitHasShownIt: true))
        state.tipKitSaid(false, verdict: false)
        XCTAssertEqual(state, SkipTipSlotState(key: key, verdict: false, tipKitDisplayable: false, tipKitHasShownIt: true))
    }

    /// The slot as `PlayerTipRows` runs it: a key change (show, followed, live gate) starts a fresh state, and each TipKit
    /// answer folds in. Returns what the slot decides after each step.
    private struct SlotRun {
        var key: PlayerTipSlotKey
        var state: SkipTipSlotState?
        /// The key changed: until the slot's task re-seeds, the old state decides nothing.
        mutating func keyChanged(to key: PlayerTipSlotKey) -> Bool? {
            self.key = key
            return PlayerTipSlot.skipTipTakesTheSlot(state, current: key)
        }
        mutating func seed(verdict: Bool) -> Bool? {
            state = SkipTipSlotState(key: key, verdict: verdict)
            return PlayerTipSlot.skipTipTakesTheSlot(state, current: key)
        }
        mutating func tipKit(_ shown: Bool, verdict: Bool) -> Bool? {
            state?.tipKitSaid(shown, verdict: verdict)
            return PlayerTipSlot.skipTipTakesTheSlot(state, current: key)
        }
    }

    /// Tip 1 showing, then the show is unfollowed (TipKit's false frees the slot, tip 3's row mounts), then followed again
    /// (or a sync rewrites the subscriptions). From the re-follow on, tip 1 is due again and TipKit lags: the slot must stay
    /// nil or true, never false, until TipKit answers, or tip 3's row is mounted when both turn displayable together.
    func test_playerTipSlot_Scenario_unfollowThenRefollowWithThePlayerOpen() {
        let show = "https://example.com/feed"
        var run = SlotRun(key: PlayerTipSlotKey(show: show, followed: true, tipsLive: true))
        XCTAssertEqual(run.seed(verdict: true), true)
        XCTAssertEqual(run.tipKit(true, verdict: true), true, "tip 1 showing")
        // Unfollow.
        XCTAssertNil(run.keyChanged(to: PlayerTipSlotKey(show: show, followed: false, tipsLive: true)))
        XCTAssertEqual(run.seed(verdict: false), false, "tip 1 cannot show for an unfollowed show: the slot is free")
        XCTAssertEqual(run.tipKit(false, verdict: false), false)
        // Follow again: the slot must not answer false while tip 1 is due and TipKit has not caught up.
        var decisions: [Bool?] = []
        decisions.append(run.keyChanged(to: PlayerTipSlotKey(show: show, followed: true, tipsLive: true)))
        decisions.append(run.seed(verdict: true))
        decisions.append(run.tipKit(false, verdict: true))   // TipKit's stale answer
        decisions.append(run.tipKit(true, verdict: true))
        XCTAssertFalse(decisions.contains(false), "re-follow: \(decisions)")
        XCTAssertEqual(decisions.last, true)
    }

    /// The gate reopens (CarPlay disconnects, tips turned back on), or TipKit is configured only after the player's slot
    /// seeded (the player as the start tab): the verdict seeded then said no. The slot re-seeds, so tip 1, now due, takes
    /// the slot before TipKit catches up instead of letting tip 3's row in.
    func test_playerTipSlot_Scenario_gateOpensAfterTheSlotSeeded() {
        let show = "https://example.com/feed"
        // Seeded while tips were not live (TipKit not configured yet, or the gate closed): the verdict said no.
        var run = SlotRun(key: PlayerTipSlotKey(show: show, followed: true, tipsLive: false))
        XCTAssertEqual(run.seed(verdict: false), false, "nothing can show while tips are not live")
        XCTAssertEqual(run.tipKit(false, verdict: false), false)
        // Tips go live with the player up.
        var decisions: [Bool?] = []
        decisions.append(run.keyChanged(to: PlayerTipSlotKey(show: show, followed: true, tipsLive: true)))
        decisions.append(run.seed(verdict: true))
        decisions.append(run.tipKit(false, verdict: true))
        decisions.append(run.tipKit(true, verdict: true))
        XCTAssertFalse(decisions.contains(false), "tips went live: \(decisions)")
        XCTAssertEqual(decisions.last, true)
    }

    /// Tip 3 showed first today and tip 1 is due later: tip 1 is held back by the ledger, so tip 3 keeps the slot.
    func test_playerTipSlot_EDGE_tip3KeepsTheSlotWhenTip1IsDueButHeldBack() {
        let key = PlayerTipSlotKey(show: "s", followed: true, tipsLive: true)
        let state = SkipTipSlotState(key: key, verdict: true, tipKitDisplayable: false, tipKitHasShownIt: false)
        XCTAssertTrue(TipSlot.secondMayShow(firstDisplayable: PlayerTipSlot.skipTipTakesTheSlot(state, current: key),
                                            firstHeldBack: true))
        XCTAssertFalse(TipSlot.secondMayShow(firstDisplayable: PlayerTipSlot.skipTipTakesTheSlot(state, current: key),
                                             firstHeldBack: false))
    }

    // MARK: - Documented constants

    func test_thresholds_areTheDocumentedNumbers() {
        XCTAssertEqual(TipThresholds.skipTaps, 3)
        XCTAssertEqual(TipThresholds.speedPicks, 1)
        XCTAssertEqual(TipThresholds.soundToggles, 1)
        XCTAssertEqual(TipThresholds.sleepTimersStarted, 2)
        XCTAssertEqual(TipThresholds.showPageVisits, 2)
        XCTAssertEqual(TipThresholds.notificationsFollowedShows, 3)
        XCTAssertEqual(TipThresholds.groupsFollowedShows, 8)
        XCTAssertEqual(TipThresholds.upNextEpisodes, 3)
        XCTAssertEqual(TipThresholds.showingDays, 2)
    }

    // MARK: - Device-local flags

    func test_settings_tipFlags_defaultsAndPersistence() {
        let settings = manager()
        XCTAssertTrue(settings.tipsEnabled, "tips are on until the listener turns them off")
        XCTAssertFalse(settings.tipsResetPending)
        XCTAssertEqual(settings.tipShowingLedger, .empty)

        let ledger = TipShowingLedger.empty.recording(tipID: "a", day: "2026-11-30")
        settings.tipsEnabled = false
        settings.tipsResetPending = true
        settings.tipShowingLedger = ledger

        let fresh = manager()
        XCTAssertFalse(fresh.tipsEnabled)
        XCTAssertTrue(fresh.tipsResetPending)
        XCTAssertEqual(fresh.tipShowingLedger, ledger)

        fresh.tipsEnabled = true
        XCTAssertTrue(manager().tipsEnabled, "turning tips back on persists, and reads true rather than the default by accident")
    }

    func test_settings_tipShowingLedger_readsEmptyWhenUndecodable() throws {
        let good = TipShowingLedger.empty.recording(tipID: "a", day: "d1")
        XCTAssertNotEqual(good, TipShowingLedger.empty, "precondition: recording changes the ledger")
        defaults.set(try JSONEncoder().encode(good), forKey: "tipShowingLedger")
        XCTAssertEqual(manager().tipShowingLedger, good, "control: a good value reads back, so the empty reads below are the fallback")
        let rows: [(String, Any)] = [
            ("garbage bytes", Data("not json".utf8)),
            ("JSON of another shape", Data(#"["a","b"]"#.utf8)),
            ("a string", "d1"),
            ("empty data", Data())]
        for (label, stored) in rows {
            defaults.set(stored, forKey: "tipShowingLedger")
            XCTAssertEqual(manager().tipShowingLedger, .empty, label)
            // A blob that doesn't decode is cleared on the first read, so view bodies don't log an error on every read.
            if stored is Data {
                XCTAssertNil(defaults.object(forKey: "tipShowingLedger"), "\(label): the undecodable blob is cleared once")
            }
        }
    }

    func test_settings_tipFlags_postObservations() {
        // Concurrency-safety: `onChange` sets it at most once; read after the mutation returns.
        final class Flag: @unchecked Sendable { var fired = false }
        let settings = manager()
        let flags = (enabled: Flag(), pending: Flag(), ledger: Flag())
        withObservationTracking { _ = settings.tipsEnabled } onChange: { flags.enabled.fired = true }
        withObservationTracking { _ = settings.tipsResetPending } onChange: { flags.pending.fired = true }
        withObservationTracking { _ = settings.tipShowingLedger } onChange: { flags.ledger.fired = true }
        settings.tipsEnabled = false
        settings.tipsResetPending = true
        settings.tipShowingLedger = TipShowingLedger.empty.recording(tipID: "a", day: "d1")
        XCTAssertTrue(flags.enabled.fired, "a Settings toggle bound to tipsEnabled must re-render")
        XCTAssertTrue(flags.pending.fired)
        XCTAssertTrue(flags.ledger.fired)
    }

    func test_settings_tipFlags_areDeviceLocal_survivingAProfileSwitch() {
        let keys = ["tipsEnabled", "tipsResetPending", "tipShowingLedger"]
        let settings = manager()
        let ledger = TipShowingLedger.empty.recording(tipID: "a", day: "2026-11-30")
        settings.tipsEnabled = false
        settings.tipsResetPending = true
        settings.tipShowingLedger = ledger
        for key in keys {
            XCTAssertNotNil(defaults.object(forKey: key), "\(key) should have been written, or this test proves nothing")
        }

        let profileID = UUID().uuidString
        settings.activeProfileId = profileID
        _ = settings.applyFromProfile(nil, profileName: "x")

        XCTAssertFalse(settings.tipsEnabled, "a profile switch must not turn tips back on")
        XCTAssertTrue(settings.tipsResetPending)
        XCTAssertEqual(settings.tipShowingLedger, ledger, "nor forget which days a tip was shown")

        let payload = settings.asProfilePayload()
        for key in keys { XCTAssertNil(payload[key], "\(key) must not sync") }

        let written = (defaults.persistentDomain(forName: suiteName) ?? [:]).keys.filter { $0.lowercased().contains("tip") }
        XCTAssertEqual(Set(written), Set(keys), "the tip flags are three plain keys, one per install")
        XCTAssertTrue(written.allSatisfy { !$0.contains(profileID) }, "no tip key carries a profile id")
    }
}
