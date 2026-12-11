import SwiftUI
import TipKit
import XCTest
import os
@testable import YourPods

/// `TipsCenter`: the one place that turns app state into TipKit traffic. Every instance here runs over a recording
/// `TipKitDriver`, so no test in this class touches real TipKit: the test host's TipKit stays unconfigured and its
/// process-wide parameters untouched (spike `UNCONFIGURED_SAFE`). Live TipKit behaviour is `TipKitLiveTests`, opt-in.
@MainActor
final class TipsCenterTests: XCTestCase {

    private var suiteName: String!
    private var defaults: UserDefaults!
    private var log: TipKitCallLog!

    override func setUp() async throws {
        try await super.setUp()
        suiteName = "TipsCenterTests-\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suiteName)
        log = TipKitCallLog()
    }

    override func tearDown() async throws {
        defaults.removePersistentDomain(forName: suiteName)
        try await super.tearDown()
    }

    // MARK: - Helpers

    private func makeSettings(onboarded: Bool = true) -> SettingsManager {
        let settings = SettingsManager(defaults: defaults)
        settings.hasCompletedOnboarding = onboarded
        return settings
    }

    private func makeCenter(_ settings: SettingsManager?, catalog: [any YourPodsTip] = []) -> TipsCenter {
        TipsCenter(settings: settings, driver: log.driver, catalog: { catalog })
    }

    /// A center that has run its launch configuration over the recording driver, with the log cleared after it.
    private func configuredCenter(_ settings: SettingsManager, catalog: [any YourPodsTip] = [],
                                  carPlay: Bool = false) -> TipsCenter {
        let center = makeCenter(settings, catalog: catalog)
        center.configureOnce(settings: settings, mode: .normal, carPlayConnected: carPlay)
        log.entries.removeAll()
        return center
    }

    private func day(_ offset: Int, from base: Date = Date()) -> Date {
        Calendar.current.date(byAdding: .day, value: offset, to: base) ?? base
    }

    private func key(_ date: Date) -> String { TipDay.key(for: date, calendar: .current) }

    private func show(_ edit: (inout PodcastSettings) -> Void) -> PodcastSettings {
        var settings = PodcastSettings()
        edit(&settings)
        return settings
    }

    // MARK: - Don't Show Tips and the gate

    func test_dontShowTips_turnsTheSwitchOffAndClosesTheGate() {
        let settings = makeSettings()
        let center = configuredCenter(settings)
        center.setTipsEnabled(true)
        center.setOnboardingComplete(true)
        XCTAssertTrue(center.gateInputs.isOpen, "precondition: the gate is open")

        XCTAssertTrue(center.handleAction(id: TipActionID.dontShowTips))

        XCTAssertFalse(settings.tipsEnabled)
        XCTAssertFalse(center.gateInputs.isOpen)
        XCTAssertEqual(log.entries.last, "gate(false)", "TipKit's gate parameter closes with the switch")
    }

    func test_otherActionIDs_areNotConsumed() {
        for id in [TipActionID.showSettings, TipActionID.turnOn, TipActionID.organizeByGenre, TipActionID.gotIt, "something.else"] {
            let settings = makeSettings()
            let center = configuredCenter(settings)
            XCTAssertFalse(center.handleAction(id: id), id)
            XCTAssertTrue(settings.tipsEnabled, "\(id) must leave the switch alone")
            XCTAssertTrue(center.gateInputs.isOpen, id)
            XCTAssertEqual(log.entries, [], "\(id) writes nothing to TipKit")
        }
    }

    func test_carPlayConnected_closesTheGate_andDisconnectReopensIt() {
        let center = configuredCenter(makeSettings())
        center.setCarPlayConnected(true)
        center.setCarPlayConnected(true)   // `didConnect` re-enters on deferred init: a repeat is a no-op
        XCTAssertFalse(center.gateInputs.isOpen)
        center.setCarPlayConnected(false)
        XCTAssertTrue(center.gateInputs.isOpen)
        XCTAssertEqual(log.entries, ["gate(false)", "gate(true)"], "the parameter is written only when the gate changes")
    }

    func test_gate_EDGE_onboardingAndSwitch_eachCloseIt() {
        let settings = makeSettings(onboarded: false)
        let center = makeCenter(settings)
        center.configureOnce(settings: settings, mode: .normal, carPlayConnected: false)
        XCTAssertFalse(center.gateInputs.isOpen, "not onboarded yet")
        XCTAssertEqual(log.entries.filter { $0.hasPrefix("gate") }, ["gate(false)"], "configure writes the seeded gate")
        center.setOnboardingComplete(true)
        XCTAssertTrue(center.gateInputs.isOpen)
        center.setTipsEnabled(false)
        XCTAssertFalse(center.gateInputs.isOpen)
        XCTAssertFalse(settings.tipsEnabled, "the Settings switch is the stored flag")
        XCTAssertEqual(log.entries.filter { $0.hasPrefix("gate") }, ["gate(false)", "gate(true)", "gate(false)"])
    }

    func test_requestHistoryReset_marksPendingAndTurnsTipsBackOn() {
        let settings = makeSettings()
        let center = configuredCenter(settings)
        _ = center.handleAction(id: TipActionID.dontShowTips)
        XCTAssertFalse(settings.tipsEnabled, "precondition")

        center.requestHistoryReset()

        XCTAssertTrue(settings.tipsResetPending, "the datastore can only be reset at the next launch, before configure")
        XCTAssertTrue(settings.tipsEnabled)
        XCTAssertTrue(center.gateInputs.isOpen)
        XCTAssertFalse(log.entries.contains("reset"), "no live reset: TipKit is already configured")
    }

    // MARK: - Launch configuration

    func test_configureOnce_perMode_configuresThenOpensTheGate() {
        let rows: [(TipsLaunchMode, [String])] = [
            (.normal, ["configure(daily)", "gate(true)"]),
            (.immediate, ["configure(immediate)", "gate(true)"]),
            (.hidden, ["hide", "configure(daily)", "gate(true)"]),
            (.unconfigured, []),
        ]
        for (mode, expected) in rows {
            log.entries.removeAll()
            let settings = makeSettings()
            let center = makeCenter(settings)
            center.configureOnce(settings: settings, mode: mode, carPlayConnected: false)
            XCTAssertEqual(log.entries, expected, "\(mode)")
            XCTAssertEqual(center.isConfigured, mode != .unconfigured, "\(mode)")
            XCTAssertEqual(center.launchMode, mode)
        }
    }

    func test_configureOnce_seedsTheGateFromSettingsAndCarPlay() {
        let rows: [(enabled: Bool, onboarded: Bool, carPlay: Bool, open: Bool)] = [
            (true, true, false, true), (false, true, false, false), (true, false, false, false), (true, true, true, false)]
        for row in rows {
            log.entries.removeAll()
            let settings = makeSettings(onboarded: row.onboarded)
            settings.tipsEnabled = row.enabled
            let center = makeCenter(settings)
            center.configureOnce(settings: settings, mode: .normal, carPlayConnected: row.carPlay)
            XCTAssertEqual(center.gateInputs.isOpen, row.open, "\(row)")
            XCTAssertEqual(log.entries.last, "gate(\(row.open))", "\(row)")
        }
    }

    func test_configureOnce_withAPendingReset_resetsBeforeConfigure_andClearsTheLedgerAndFlag() {
        let settings = makeSettings()
        settings.tipShowingLedger = TipShowingLedger.empty.recording(tipID: "a", day: "2026-11-30")
        settings.tipsResetPending = true
        let center = makeCenter(settings)

        center.configureOnce(settings: settings, mode: .normal, carPlayConnected: false)

        XCTAssertEqual(log.entries, ["reset", "configure(daily)", "gate(true)"])
        XCTAssertEqual(settings.tipShowingLedger, .empty)
        XCTAssertFalse(settings.tipsResetPending)
    }

    func test_configureOnce_EDGE_aResetThatThrows_staysPendingForTheNextLaunch() {
        let settings = makeSettings()
        let ledger = TipShowingLedger.empty.recording(tipID: "a", day: "2026-11-30")
        settings.tipShowingLedger = ledger
        settings.tipsResetPending = true
        log.resetError = TipsCenterTestError.failed
        let center = makeCenter(settings)

        center.configureOnce(settings: settings, mode: .normal, carPlayConnected: false)

        XCTAssertTrue(settings.tipsResetPending, "asked again next launch")
        XCTAssertEqual(settings.tipShowingLedger, ledger, "the ledger still matches the datastore that was not reset")
        XCTAssertEqual(log.entries, ["reset", "configure(daily)", "gate(true)"], "tips still run on the old datastore")
    }

    func test_configureOnce_EDGE_aConfigureThatThrows_leavesTipsOff() {
        let settings = makeSettings()
        log.configureError = TipsCenterTestError.failed
        let center = makeCenter(settings, catalog: [RetiredBySkipTip()])
        center.configureOnce(settings: settings, mode: .normal, carPlayConnected: false)
        XCTAssertFalse(center.isConfigured)

        center.record(.skipButtonTapped)
        center.featureUsed(.perShowSkipDistance)
        center.setCarPlayConnected(true)
        XCTAssertEqual(log.entries, ["configure(daily)"], "nothing reaches TipKit after a failed configure")
    }

    func test_configureOnce_unconfigured_bindsSettingsButSendsTipKitNothing() {
        let settings = makeSettings()
        let center = makeCenter(nil, catalog: [RetiredBySkipTip()])
        center.configureOnce(settings: settings, mode: .unconfigured, carPlayConnected: false)

        center.record(.skipButtonTapped)
        center.featureUsed(.perShowSkipDistance)
        center.setPlayingShowFollowed(true)
        center.tipBecameVisible(RetiredBySkipTip(), now: Date())
        XCTAssertTrue(center.handleAction(id: TipActionID.dontShowTips))

        XCTAssertEqual(log.entries, [], "a test host's TipKit is never configured, and never written")
        XCTAssertEqual(settings.tipShowingLedger, .empty, "and no tip can have been on screen: no day recorded")
        XCTAssertFalse(settings.tipsEnabled, "the switch still works: settings were bound")
    }

    func test_configureOnce_runsOncePerCenter() {
        let settings = makeSettings()
        let center = makeCenter(settings)
        center.configureOnce(settings: settings, mode: .normal, carPlayConnected: false)
        center.configureOnce(settings: settings, mode: .immediate, carPlayConnected: false)
        XCTAssertEqual(log.entries.filter { $0.hasPrefix("configure") }, ["configure(daily)"], "a second Mac window does nothing")
        XCTAssertEqual(center.launchMode, .normal)
    }

    // MARK: - The two-day cap

    func test_tipBecameVisible_recordsTodayOnce_andRetiresOnTheThirdDay() {
        let settings = makeSettings()
        let center = configuredCenter(settings)
        let tip = RetiredBySkipTip()
        let base = Date()

        center.tipBecameVisible(tip, now: base)
        center.tipBecameVisible(tip, now: base)
        XCTAssertEqual(settings.tipShowingLedger, TipShowingLedger.empty.recording(tipID: tip.id, day: key(base)),
                       "the same day twice is one day")
        center.tipBecameVisible(tip, now: day(1, from: base))
        let afterTwoDays = settings.tipShowingLedger
        XCTAssertEqual(afterTwoDays, TipShowingLedger.empty.recording(tipID: tip.id, day: key(base))
            .recording(tipID: tip.id, day: key(day(1, from: base))))
        XCTAssertFalse(center.isRetired(tipID: tip.id, now: day(1, from: base)), "a tip stays all of its last day")
        XCTAssertEqual(log.entries, [])

        center.tipBecameVisible(tip, now: day(2, from: base))

        XCTAssertEqual(settings.tipShowingLedger, afterTwoDays, "a third day is never recorded")
        XCTAssertTrue(center.isRetired(tipID: tip.id, now: day(2, from: base)))
        XCTAssertEqual(log.entries, ["invalidate(\(tip.id), displayCountExceeded)"])
    }

    /// The ledger cannot refuse a third day by itself, so an expired tip is retired at launch, before the gate
    /// (every tip's first rule) opens, and so before it can be shown again.
    func test_launchSweep_retiresAnExpiredTip_beforeTheGateOpens() {
        let settings = makeSettings()
        let expired = RetiredBySkipTip(), fresh = RetiredBySpeedTip()
        settings.tipShowingLedger = TipShowingLedger.empty
            .recording(tipID: expired.id, day: key(day(-3))).recording(tipID: expired.id, day: key(day(-2)))
            .recording(tipID: fresh.id, day: key(day(-1)))
        let ledger = settings.tipShowingLedger
        let center = makeCenter(settings, catalog: [expired, fresh])

        center.configureOnce(settings: settings, mode: .normal, carPlayConnected: false)

        let retire = log.entries.firstIndex(of: "invalidate(\(expired.id), displayCountExceeded)")
        let gate = log.entries.firstIndex(of: "gate(true)")
        XCTAssertNotNil(retire, "the expired tip is retired at launch: \(log.entries)")
        XCTAssertLessThan(retire ?? .max, gate ?? .min, "and before the gate opens: \(log.entries)")
        XCTAssertFalse(log.entries.contains { $0.contains(fresh.id) }, "a tip with a day left is not retired")

        center.tipBecameVisible(expired, now: Date())
        XCTAssertEqual(settings.tipShowingLedger, ledger, "the backstop never records a third day either")
    }

    /// One tip a day. TipKit's daily frequency holds back an inline tip after a popover, but not a popover after an inline
    /// tip, nor two at once (TipKitLiveTests, iOS 27.2), so the ledger decides: the first tip to show today wins the day.
    func test_oneTipADay_theFirstToShowWins_andTheOtherRecordsNoDay() {
        let settings = makeSettings()
        let center = configuredCenter(settings)
        let first = RetiredBySkipTip(), second = RetiredBySpeedTip()
        let today = Date(), tomorrow = day(1, from: today)

        center.tipBecameVisible(first, now: today)
        XCTAssertFalse(center.isHeldBack(tipID: first.id, now: today), "the tip that showed keeps its day")
        XCTAssertTrue(center.isHeldBack(tipID: second.id, now: today), "another tip waits")

        center.tipBecameVisible(second, now: today)
        XCTAssertEqual(settings.tipShowingLedger, TipShowingLedger.empty.recording(tipID: first.id, day: key(today)),
                       "a held-back tip burns none of its two days")
        XCTAssertEqual(log.entries, [], "and is not retired: it is only waiting")
        XCTAssertFalse(center.isHeldBack(tipID: second.id, now: tomorrow), "it may show tomorrow")
    }

    /// The full player's tip slot and every inline tip row ask `isHeldBack` from bodies that re-render twice a second while
    /// audio plays (a hot path: no `UserDefaults` I/O, no JSON coding there). Only the first read loads the
    /// ledger; every later one, a write, a reset to empty and the turn of the day are answered from memory, and stay right.
    func test_isHeldBack_onEveryPlaybackTick_readsNoDefaults_andStaysRight() throws {
        let suite = "TipsCenterTests.ledgerReads-\(UUID().uuidString)"
        let counting = try XCTUnwrap(LedgerReadCountingDefaults(suiteName: suite))
        defer { counting.removePersistentDomain(forName: suite) }
        let today = Date()
        let tomorrow = day(1, from: today)
        counting.set(try JSONEncoder().encode(TipShowingLedger.empty.recording(tipID: "other", day: key(today))),
                     forKey: "tipShowingLedger")
        let settings = SettingsManager(defaults: counting)
        settings.hasCompletedOnboarding = true
        let center = configuredCenter(settings)
        let afterLaunch = counting.ledgerReads

        XCTAssertTrue(center.isHeldBack(tipID: "mine", now: today), "precondition: the stored ledger holds this tip back")
        XCTAssertLessThanOrEqual(counting.ledgerReads - afterLaunch, 1, "at most the first read loads the ledger")
        let loaded = counting.ledgerReads
        for _ in 1...10 { XCTAssertTrue(center.isHeldBack(tipID: "mine", now: today)) }
        XCTAssertEqual(counting.ledgerReads, loaded, "a playback tick read the showing ledger from UserDefaults")

        XCTAssertFalse(center.isHeldBack(tipID: "mine", now: tomorrow), "the hold lifts at midnight")
        settings.tipShowingLedger = .empty
        XCTAssertFalse(center.isHeldBack(tipID: "mine", now: today), "a reset ledger holds nothing back")
        settings.tipShowingLedger = TipShowingLedger.empty.recording(tipID: "other", day: key(today))
        XCTAssertTrue(center.isHeldBack(tipID: "mine", now: today), "a day recorded later holds it back again")
        XCTAssertEqual(counting.ledgerReads, loaded, "writes and the day's turn are answered from memory too")
        XCTAssertEqual(SettingsManager(defaults: counting).tipShowingLedger, settings.tipShowingLedger,
                       "and every write still reaches UserDefaults")
    }

    func test_oneTipADay_EDGE_immediateModeAndAnUnboundCenterHoldNothingBack() {
        let settings = makeSettings()
        settings.tipShowingLedger = TipShowingLedger.empty.recording(tipID: "other", day: key(Date()))
        let immediate = makeCenter(settings)
        immediate.configureOnce(settings: settings, mode: .immediate, carPlayConnected: false)
        XCTAssertFalse(immediate.isHeldBack(tipID: "mine", now: Date()), "-YourPodsTips immediate shows each tip at once")
        immediate.tipBecameVisible(RetiredBySkipTip(), now: Date())
        XCTAssertTrue(settings.tipShowingLedger.anyOtherTipShown(on: key(Date()), except: "other"),
                      "and still records the day it showed")

        let normal = configuredCenter(settings)
        XCTAssertTrue(normal.isHeldBack(tipID: "mine", now: Date()), "control: a normal launch holds it back")
        settings.tipShowingLedger = .empty
        XCTAssertFalse(normal.isHeldBack(tipID: "mine", now: Date()), "and nothing is held back once nothing showed today")
        XCTAssertFalse(makeCenter(nil).isHeldBack(tipID: "mine", now: Date()))
    }

    // MARK: - A day is recorded only for a tip that reached the screen

    /// TipKit saying a tip may show is not the tip on screen: a popover whose anchor never appeared, or an inline row that
    /// never drew, records no day and holds no other tip back. Once the view is on screen, the day is recorded.
    func test_showingRecorder_recordsADayOnlyOnceTheViewIsOnScreen() {
        for kind in [TipShowingRecorder.Kind.popover, .inline] {
            let settings = makeSettings()
            settings.tipShowingLedger = .empty
            let center = configuredCenter(settings)
            let recorder = TipShowingRecorder(kind: kind, center: center)
            let tip = RetiredBySkipTip(), other = RetiredBySpeedTip()
            let today = Date()

            recorder.setDisplayable(true, tip: tip, now: today)
            XCTAssertEqual(settings.tipShowingLedger, .empty, "\(kind): allowed by TipKit but never on screen records no day")
            XCTAssertFalse(center.isHeldBack(tipID: other.id, now: today), "\(kind): and holds no other tip back")

            recorder.setAppeared(true, tip: tip, now: today)
            recorder.setDrawn(true, tip: tip, now: today)
            recorder.setVisible(true, tip: tip, now: today)   // what onScrollVisibilityChange reports for an inline row
            XCTAssertEqual(settings.tipShowingLedger, TipShowingLedger.empty.recording(tipID: tip.id, day: key(today)),
                           "\(kind): on screen and allowed records today")
            XCTAssertTrue(center.isHeldBack(tipID: other.id, now: today), "\(kind): and wins the day")
        }
    }

    func test_showingRecorder_EDGE_offScreenOrNotAllowed_recordsNothing_andReappearingNextDayRecordsThatDay() {
        let settings = makeSettings()
        settings.tipShowingLedger = .empty
        let center = configuredCenter(settings)
        let recorder = TipShowingRecorder(kind: .popover, center: center)
        let tip = RetiredBySkipTip()
        let today = Date(), tomorrow = day(1, from: today)

        recorder.setAppeared(true, tip: tip, now: today)
        XCTAssertEqual(settings.tipShowingLedger, .empty, "an anchor on screen whose tip TipKit does not allow records nothing")
        recorder.setAppeared(false, tip: tip, now: today)
        recorder.setDisplayable(true, tip: tip, now: today)
        XCTAssertEqual(settings.tipShowingLedger, .empty, "an allowed tip whose anchor has gone records nothing")

        recorder.setAppeared(true, tip: tip, now: tomorrow)
        XCTAssertEqual(settings.tipShowingLedger, TipShowingLedger.empty.recording(tipID: tip.id, day: key(tomorrow)))
    }

    /// An inline tip that leaves the screen (tab switch, navigation push) and comes back is drawn at the same height, so
    /// no size change fires: appearing again must count by itself, or no later day is ever recorded.
    func test_showingRecorder_inline_reappearingAtTheSameHeight_recordsTheLaterDay() {
        let settings = makeSettings()
        settings.tipShowingLedger = .empty
        let center = configuredCenter(settings)
        let recorder = TipShowingRecorder(kind: .inline, center: center)
        let tip = RetiredBySkipTip()
        let today = Date(), tomorrow = day(1, from: today)

        recorder.setDisplayable(true, tip: tip, now: today)
        recorder.setVisible(true, tip: tip, now: today)
        recorder.setAppeared(true, tip: tip, now: today)
        XCTAssertEqual(settings.tipShowingLedger, .empty, "appeared but not yet drawn records nothing")
        recorder.setDrawn(true, tip: tip, now: today)
        XCTAssertEqual(settings.tipShowingLedger, TipShowingLedger.empty.recording(tipID: tip.id, day: key(today)))

        recorder.setAppeared(false, tip: tip, now: today)
        recorder.setAppeared(true, tip: tip, now: tomorrow)   // same height: no setDrawn call

        XCTAssertEqual(settings.tipShowingLedger, TipShowingLedger.empty
            .recording(tipID: tip.id, day: key(today)).recording(tipID: tip.id, day: key(tomorrow)),
                       "re-appearing on a later day records that day")
    }

    /// An inline row at the bottom of a scroll view has appeared and drawn, and TipKit allows it, while it sits below the
    /// fold or only peeks in (less than half visible). Nobody has seen it: no day, and no other tip held back. Scrolled
    /// into view, the day is recorded. Until the viewport reports, an inline row counts as not visible.
    func test_showingRecorder_inline_belowTheFold_recordsNoDay_untilScrolledIntoView() {
        let settings = makeSettings()
        settings.tipShowingLedger = .empty
        let center = configuredCenter(settings)
        let recorder = TipShowingRecorder(kind: .inline, center: center)
        let tip = RetiredBySkipTip(), other = RetiredBySpeedTip()
        let today = Date()

        recorder.setDisplayable(true, tip: tip, now: today)
        recorder.setAppeared(true, tip: tip, now: today)
        recorder.setDrawn(true, tip: tip, now: today)
        XCTAssertEqual(settings.tipShowingLedger, .empty, "no visibility reported yet: no day")
        recorder.setVisible(false, tip: tip, now: today)
        XCTAssertEqual(settings.tipShowingLedger, .empty, "below the fold, or peeking: no day")
        XCTAssertFalse(center.isHeldBack(tipID: other.id, now: today), "and no other tip held back")

        recorder.setVisible(true, tip: tip, now: today)
        XCTAssertEqual(settings.tipShowingLedger, TipShowingLedger.empty.recording(tipID: tip.id, day: key(today)),
                       "scrolled into view records today")
        XCTAssertTrue(center.isHeldBack(tipID: other.id, now: today), "and wins the day")
    }

    func test_showingRecorder_popover_needsNoVisibilityReport() {
        // A popover is presented over everything, so its anchor's place in a scroll view does not hide it.
        let settings = makeSettings()
        settings.tipShowingLedger = .empty
        let center = configuredCenter(settings)
        let recorder = TipShowingRecorder(kind: .popover, center: center)
        let tip = RetiredBySkipTip()
        recorder.setDisplayable(true, tip: tip, now: Date())
        recorder.setAppeared(true, tip: tip, now: Date())
        XCTAssertNotEqual(settings.tipShowingLedger, .empty)
    }

    func test_inlineWrapper_reportsScrollVisibilityAtHalf() throws {
        let url = SourceScanning.repoRoot().appendingPathComponent("YourPods/YourPods/Tips/YourPodsTip.swift")
        let text = String(SourceScanning.masked(try String(contentsOf: url, encoding: .utf8)))
            .filter { !$0.isWhitespace }
        let wrapper = try XCTUnwrap(text.range(of: "structYourPodsInlineTip"))
        let after = text[wrapper.lowerBound...]
        let end = after.range(of: "privateenumTipActionRouting")?.lowerBound ?? after.endIndex
        XCTAssertTrue(after[..<end].contains(".onScrollVisibilityChange(threshold:0.5){recorder.setVisible($0,tip:tip)}"),
                      "the inline wrapper tells its recorder whether at least half of the row is in view")
    }

    func test_profileSwitch_neitherResetsNorReplays() {
        let settings = makeSettings()
        settings.activeProfileId = "a"
        let center = configuredCenter(settings)
        center.tipBecameVisible(RetiredBySkipTip(), now: Date())
        _ = center.handleAction(id: TipActionID.dontShowTips)
        let ledger = settings.tipShowingLedger
        XCTAssertNotEqual(ledger, .empty, "precondition")

        settings.activeProfileId = "b"
        _ = settings.applyFromProfile(nil, profileName: "b")

        XCTAssertEqual(settings.tipShowingLedger, ledger, "tip history is per install, not per profile")
        XCTAssertFalse(settings.tipsEnabled)
        XCTAssertFalse(settings.tipsResetPending)
        XCTAssertFalse(center.gateInputs.isOpen)
    }

    // MARK: - Eligibility a screen works out

    /// Tips 6 to 8 are eligible on what their screen works out. A screen can decide before the root task configures TipKit,
    /// and its keyed task does not run again, so the center keeps the value and writes it once configured; after that it
    /// writes only changes, and never in an unconfigured test host.
    func test_setEligible_beforeConfigure_isAppliedOnConfigure_thenOnlyOnChange() {
        let settings = makeSettings()
        let center = makeCenter(settings)
        center.setEligible(.notifications, true)
        XCTAssertEqual(log.entries, [], "nothing reaches TipKit before configure")

        center.configureOnce(settings: settings, mode: .normal, carPlayConnected: false)
        XCTAssertTrue(log.entries.contains("eligible(notifications, true)"), "replayed on configure: \(log.entries)")

        log.entries.removeAll()
        center.setEligible(.notifications, true)
        XCTAssertEqual(log.entries, [], "unchanged: not written again")
        center.setEligible(.notifications, false)
        XCTAssertEqual(log.entries, ["eligible(notifications, false)"])

        let host = makeCenter(settings)
        log.entries.removeAll()
        host.configureOnce(settings: settings, mode: .unconfigured, carPlayConnected: false)
        host.setEligible(.notifications, true)
        XCTAssertEqual(log.entries, [], "a test host writes nothing")
    }

    // MARK: - Features in use retire their tips

    func test_featureUsed_invalidatesOnlyTheTipsThatFeatureRetires() {
        let center = configuredCenter(makeSettings(), catalog: [RetiredBySkipTip(), RetiredBySpeedTip()])
        center.featureUsed(.perShowSkipDistance)
        XCTAssertEqual(log.entries, ["invalidate(test.skip, actionPerformed)"])
        log.entries.removeAll()
        center.featureUsed(.groups)
        XCTAssertEqual(log.entries, [])
    }

    func test_libraryState_retiresTheTipsOfEachFeatureInUse() {
        let catalog: [any YourPodsTip] = [RetiredBySkipTip(), RetiredBySpeedTip(), RetiredBySoundTip(), RetiredBySettingsTip()]
        let rows: [(PodcastSettings, [String])] = [
            (show { $0.skipForwardSeconds = 30 }, ["test.skip", "test.settings"]),
            (show { $0.playbackSpeed = 1.5 }, ["test.speed", "test.settings"]),
            (show { $0.trimSilence = false }, ["test.sound", "test.settings"]),
            (show { $0.autoDownloadNewEpisodes = true }, ["test.settings"]),
            (show { $0.notificationsEnabled = true }, []),
        ]
        for (showSettings, retired) in rows {
            log.entries.removeAll()
            let center = configuredCenter(makeSettings(), catalog: catalog)
            center.applyLibraryState(ShowSettingsUsage([showSettings, nil]))
            XCTAssertEqual(Set(log.entries), Set(retired.map { "invalidate(\($0), actionPerformed)" }), "\(showSettings)")
        }
    }

    func test_libraryState_EDGE_theSameUsageTwiceSendsNothingNew() {
        let center = configuredCenter(makeSettings(), catalog: [RetiredBySkipTip()])
        let usage = ShowSettingsUsage([show { $0.skipForwardSeconds = 30 }])
        center.applyLibraryState(usage)
        center.applyLibraryState(usage)
        XCTAssertEqual(log.entries, ["invalidate(test.skip, actionPerformed)"], "every foregrounding re-reads the library")
    }

    func test_libraryState_appliedBeforeConfigure_isKeptForConfigure() {
        let settings = makeSettings()
        let center = makeCenter(settings, catalog: [RetiredBySkipTip()])
        let usage = ShowSettingsUsage([show { $0.skipForwardSeconds = 30 }])

        center.applyLibraryState(usage)
        XCTAssertEqual(center.lastLibraryUsage, usage)
        XCTAssertEqual(log.entries, [], "nothing reaches an unconfigured TipKit")

        center.configureOnce(settings: settings, mode: .normal, carPlayConnected: false)
        XCTAssertTrue(log.entries.contains("invalidate(test.skip, actionPerformed)"),
                      "the library state that arrived first is applied once TipKit is configured: \(log.entries)")
    }

    func test_automaticSleepTimer_retiresItsTip_whenOn_andAtLaunchWhenAlreadyOn() {
        let center = configuredCenter(makeSettings(), catalog: [RetiredByAutoSleepTip()])
        center.applyAutomaticSleepTimer(isOn: false)
        XCTAssertEqual(log.entries, [])
        center.applyAutomaticSleepTimer(isOn: true)
        XCTAssertEqual(log.entries, ["invalidate(test.autoSleep, actionPerformed)"])

        log.entries.removeAll()
        let settings = makeSettings()
        settings.sleepTimerAutoEnabled = true
        _ = configuredCenterKeepingLog(settings, catalog: [RetiredByAutoSleepTip()])
        XCTAssertTrue(log.entries.contains("invalidate(test.autoSleep, actionPerformed)"), "\(log.entries)")
    }

    private func configuredCenterKeepingLog(_ settings: SettingsManager, catalog: [any YourPodsTip]) -> TipsCenter {
        let center = makeCenter(settings, catalog: catalog)
        center.configureOnce(settings: settings, mode: .normal, carPlayConnected: false)
        return center
    }

    // MARK: - Events and parameters

    func test_record_donatesEachEvent() {
        let center = configuredCenter(makeSettings(), catalog: YourPodsTipCatalog.all)
        let events: [TipEvent] = [.skipButtonTapped, .speedPicked, .soundOptionToggled, .sleepTimerStartedFromSheet, .showPageVisited]
        for event in events { center.record(event) }
        XCTAssertEqual(log.entries, events.map { "donate(\($0))" })
    }

    func test_record_EDGE_closedGate_donatesNothing() {
        // Tips off ("Don't Show Tips" or the Settings switch), onboarding not done, or CarPlay connected: no tip can show,
        // so a skip press is not logged into TipKit's store for the life of the install.
        let rows: [(label: String, tipsOn: Bool, onboarded: Bool, carPlay: Bool)] = [
            ("tips off", false, true, false),
            ("not onboarded", true, false, false),
            ("CarPlay connected", true, true, true),
        ]
        for row in rows {
            let settings = makeSettings(onboarded: row.onboarded)
            settings.tipsEnabled = row.tipsOn
            let center = configuredCenter(settings, catalog: YourPodsTipCatalog.all, carPlay: row.carPlay)
            XCTAssertFalse(center.gateInputs.isOpen, "precondition: \(row.label) closes the gate")
            center.record(.skipButtonTapped)
            center.record(.speedPicked)
            XCTAssertEqual(log.entries, [], row.label)
            log.entries.removeAll()
        }
    }

    func test_record_EDGE_dontShowTips_stopsDonations() {
        let center = configuredCenter(makeSettings(), catalog: YourPodsTipCatalog.all)
        center.record(.skipButtonTapped)
        XCTAssertEqual(log.entries, ["donate(skipButtonTapped)"], "control: an open gate donates")
        XCTAssertTrue(center.handleAction(id: TipActionID.dontShowTips))
        log.entries.removeAll()
        center.record(.skipButtonTapped)
        XCTAssertEqual(log.entries, [])
    }

    func test_record_skipsAnEventWhoseTipsHaveAllRetired_andAsksTipKitOnceItHas() {
        let center = configuredCenter(makeSettings(), catalog: [RetiredBySkipTip()])
        center.record(.skipButtonTapped)
        XCTAssertEqual(log.entries, ["donate(skipButtonTapped)"], "control: a tip still counts it")
        log.entries.removeAll()

        log.invalidatedIDs = ["test.skip"]
        let reads = log.statusReads
        center.record(.skipButtonTapped)
        center.record(.skipButtonTapped)
        XCTAssertEqual(log.entries, [], "the only tip that counts skips has retired")
        XCTAssertEqual(log.statusReads - reads, 1, "a retired event is remembered: a later press costs a set lookup")

        center.record(.speedPicked)
        XCTAssertEqual(log.entries, [], "an event no tip counts is not donated")
    }

    func test_isInvalidated_asksTheDriver() {
        let center = configuredCenter(makeSettings())
        XCTAssertFalse(center.isInvalidated(NotificationsTip()))
        log.invalidatedIDs = ["newEpisodeNotifications"]
        XCTAssertTrue(center.isInvalidated(NotificationsTip()))
    }

    func test_applyNewEpisodeNotifications_retiresTip6OnlyWhenOn() {
        let center = configuredCenter(makeSettings(), catalog: YourPodsTipCatalog.all)
        center.applyNewEpisodeNotifications(isOn: false)
        XCTAssertEqual(log.entries, [])
        center.applyNewEpisodeNotifications(isOn: true)
        XCTAssertEqual(log.entries, ["invalidate(newEpisodeNotifications, actionPerformed)"])
    }

    func test_eventStore_idsAreTipsEventAndTheCaseName() {
        let rows: [(TipEvent, String)] = [
            (.skipButtonTapped, "tips.event.skipButtonTapped"), (.speedPicked, "tips.event.speedPicked"),
            (.soundOptionToggled, "tips.event.soundOptionToggled"),
            (.sleepTimerStartedFromSheet, "tips.event.sleepTimerStartedFromSheet"),
            (.showPageVisited, "tips.event.showPageVisited")]
        for (event, id) in rows { XCTAssertEqual(TipEventStore.event(for: event).id, id) }
    }

    func test_playingShowFollowed_isWrittenOnChange_andCarriedIntoConfigure() {
        let settings = makeSettings()
        let center = makeCenter(settings)
        center.setPlayingShowFollowed(true)
        XCTAssertEqual(log.entries, [], "not before configure")
        center.configureOnce(settings: settings, mode: .normal, carPlayConnected: false)
        XCTAssertTrue(log.entries.contains("followed(true)"), "\(log.entries)")
        log.entries.removeAll()
        center.setPlayingShowFollowed(true)
        center.setPlayingShowFollowed(false)
        XCTAssertEqual(log.entries, ["followed(false)"])
    }

    /// Tip 1's app-side verdict for the player's tip slot: what its rules read, from the center's gate, TipKit's status and
    /// TipKit's own count of skip presses. Closed while TipKit is not configured.
    func test_perShowSkipTipVerdict_readsTheGateStatusAndSkipCount() {
        let settings = makeSettings()
        let unconfigured = makeCenter(settings)
        log.skipTaps = TipThresholds.skipTaps
        XCTAssertFalse(unconfigured.perShowSkipTipVerdict(followed: true), "TipKit not configured: no tip")

        let center = configuredCenter(settings)
        XCTAssertTrue(center.perShowSkipTipVerdict(followed: true))
        XCTAssertFalse(center.perShowSkipTipVerdict(followed: false), "the playing show is not followed")
        log.skipTaps = TipThresholds.skipTaps - 1
        XCTAssertFalse(center.perShowSkipTipVerdict(followed: true), "not enough skip presses")
        log.skipTaps = TipThresholds.skipTaps
        center.setCarPlayConnected(true)
        XCTAssertFalse(center.perShowSkipTipVerdict(followed: true), "the gate is closed")
        center.setCarPlayConnected(false)
        log.invalidatedIDs = [PerShowSkipTip().id]
        XCTAssertFalse(center.perShowSkipTipVerdict(followed: true), "TipKit retired tip 1")
        XCTAssertEqual(log.entries.filter { $0.hasPrefix("donate") }, [], "a read donates nothing")
    }

    /// Whether tips are live (TipKit configured, gate open), as something a view can observe: the player's tip slot keys its
    /// task on it, so it seeds again when TipKit is configured after it seeded or the gate reopens with the player up.
    /// Written only when it changes; a donation never touches it.
    func test_tipsLive_followsConfigureAndTheGate_observably() {
        let settings = makeSettings()
        let center = makeCenter(settings, catalog: [PerShowSkipTip()])
        XCTAssertFalse(center.live.isOpen, "not configured: not live")
        let changed = OSAllocatedUnfairLock(initialState: 0)
        var changes: Int { changed.withLock { $0 } }
        func track() {
            withObservationTracking { _ = center.live.isOpen } onChange: { changed.withLock { $0 += 1 } }
        }
        track()
        center.configureOnce(settings: settings, mode: .normal, carPlayConnected: false)
        XCTAssertTrue(center.live.isOpen, "configured with the gate open")
        XCTAssertEqual(changes, 1)
        track()
        center.record(.skipButtonTapped)
        center.setPlayingShowFollowed(true)
        center.setOnboardingComplete(true)
        XCTAssertEqual(changes, 1, "nothing that leaves the gate as it is reaches observers")
        center.setCarPlayConnected(true)
        XCTAssertFalse(center.live.isOpen, "CarPlay closes the gate")
        XCTAssertEqual(changes, 2)
        track()
        center.setCarPlayConnected(false)
        XCTAssertTrue(center.live.isOpen, "and it reopens")
        XCTAssertEqual(changes, 3)
        track()
        center.setTipsEnabled(false)
        XCTAssertFalse(center.live.isOpen, "tips turned off")
        XCTAssertEqual(changes, 4)
    }

    func test_tipsLive_staysClosedWhenConfigureFails_orTheGateIsClosedAtLaunch() {
        let settings = makeSettings(onboarded: false)
        let center = makeCenter(settings)
        center.configureOnce(settings: settings, mode: .normal, carPlayConnected: false)
        XCTAssertFalse(center.live.isOpen, "onboarding not done: the gate is closed")
        center.setOnboardingComplete(true)
        XCTAssertTrue(center.live.isOpen)

        log.configureError = TipsCenterTestError.failed
        let failing = makeCenter(makeSettings())
        failing.configureOnce(settings: makeSettings(), mode: .normal, carPlayConnected: false)
        XCTAssertFalse(failing.live.isOpen, "configure threw: tips are off this launch")
    }

    // MARK: - The tip protocol and catalog

    func test_sharedDefaults_areTheWitnesses() {
        XCTAssertEqual(RetiredBySkipTip().actions.map(\.id), ["test.action", TipActionID.dontShowTips])
        XCTAssertEqual(RetiredBySkipTip().rules.count, 2, "the gate rule, then the tip's own")
        XCTAssertEqual(RetiredBySpeedTip().actions.map(\.id), [TipActionID.dontShowTips], "a tip with no actions still offers it")
        XCTAssertEqual(RetiredBySpeedTip().rules.count, 1, "a tip with no rules of its own still has the gate")
        XCTAssertEqual(TipActions.showSettings().id, TipActionID.showSettings)
    }

    func test_catalog_isNotEmpty() {   // so the two catalog tests below cannot pass vacuously
        XCTAssertFalse(YourPodsTipCatalog.all.isEmpty)
    }

    func test_everyCatalogTip_endsWithDontShowTips() {
        for tip in YourPodsTipCatalog.all { XCTAssertEqual(tip.actions.last?.id, TipActionID.dontShowTips, tip.id) }
    }

    func test_catalogTipIDs_areUnique() {
        let ids = YourPodsTipCatalog.all.map(\.id)
        XCTAssertEqual(ids.count, Set(ids).count, "duplicate tip ids share one TipKit record: \(ids)")
    }

    func test_catalog_tipsRetiredBy_filtersOnTheTipType() {
        XCTAssertTrue(YourPodsTipCatalog.tips(retiredBy: .groups).allSatisfy { type(of: $0).retiredBy.contains(.groups) })
    }

    // MARK: - Tips stay off in test hosts

    func test_thisTestHost_resolvesToUnconfigured() {
        XCTAssertEqual(TipsCenter.launchModeForThisProcess(), .unconfigured, "the expression the app passes to configureOnce")
        XCTAssertEqual(TipsCenter.launchModeForThisProcess(arguments: ["app", "-YourPodsTips", "immediate"]), .immediate,
                       "control: an explicit argument still wins")
    }

    func test_theAppsSharedCenter_inThisTestHost_leftTipKitUnconfigured() async {
        // A parallel test clone does not always run the root `.task` (and a hosted Mac test never did): either the launch
        // task chose unconfigured, or it has not run. Never configured.
        let deadline = Date().addingTimeInterval(10)
        while TipsCenter.shared.launchMode == nil && Date() < deadline { await Task.yield() }
        XCTAssertTrue([nil, .unconfigured].contains(TipsCenter.shared.launchMode), "\(String(describing: TipsCenter.shared.launchMode))")
        XCTAssertFalse(TipsCenter.shared.isConfigured)
    }

    func test_wiring_appConfiguresAfterTheLaunchClaim_withThisProcessMode() throws {
        let app = SourceScanning.masked(try source("YourPods/YourPods/YourPodsApp.swift"))
        let claim = try XCTUnwrap(SourceScanning.indices(of: "guard LaunchOnce.startup.claim()", in: app).first)
        let configure = try XCTUnwrap(SourceScanning.indices(of: "TipsCenter.shared.configureOnce(", in: app).first)
        XCTAssertLessThan(claim, configure)
        XCTAssertFalse(SourceScanning.indices(of: "TipsCenter.launchModeForThisProcess()", in: app).isEmpty)
        XCTAssertFalse(SourceScanning.indices(of: "TipsCenter.shared.bind(settings: settings)", in: app).isEmpty)
        XCTAssertEqual(SourceScanning.indices(
            of: "CarPlayService.shared.connectionChanged = { TipsCenter.shared.setCarPlayConnected($0) }", in: app).count, 1)

        let carPlay = SourceScanning.masked(try source("YourPods/YourPods/Services/CarPlayService.swift"))
        XCTAssertEqual(SourceScanning.indices(of: "connectionChanged?(true)", in: carPlay).count, 1)
        XCTAssertEqual(SourceScanning.indices(of: "connectionChanged?(false)", in: carPlay).count, 1)
        XCTAssertTrue(SourceScanning.indices(of: "Tips", in: carPlay).isEmpty, "CarPlayService only names a generic hook")

        let content = SourceScanning.masked(try source("YourPods/YourPods/Views/ContentView.swift"))
        XCTAssertEqual(SourceScanning.indices(of: ".onChange(of: settingsManager.hasCompletedOnboarding)", in: content).count, 1,
                       "one onboarding handler, which GetStartedPlayedLatchTests reads")
        XCTAssertEqual(SourceScanning.indices(of: "TipsCenter.shared.setOnboardingComplete(done)", in: content).count, 1)
        XCTAssertEqual(SourceScanning.indices(of: "TipsCenter.shared.applyAutomaticSleepTimer(isOn: on)", in: content).count, 1)
        XCTAssertEqual(SourceScanning.indices(
            of: ".onChange(of: settingsManager.newEpisodeNotificationsEnabled) { _, on in TipsCenter.shared.applyNewEpisodeNotifications(isOn: on) }",
            in: content).count, 1, "notifications turned on anywhere retire tip 6, even while the Library is not mounted")
        XCTAssertEqual(SourceScanning.indices(of: "TipsLibraryObserver()", in: content).count, 1)
        XCTAssertTrue(SourceScanning.indices(of: "ShowSettingsUsage", in: content).isEmpty,
                      "the library is read in TipsLibraryObserver, so the root body does not observe it")
    }

    private func source(_ path: String) throws -> String {
        try String(contentsOf: SourceScanning.repoRoot().appendingPathComponent(path), encoding: .utf8)
    }
}

// MARK: - Test doubles

enum TipsCenterTestError: Error { case failed }

/// Records every call the center makes to TipKit, as one line each.
@MainActor
final class TipKitCallLog {
    var entries: [String] = []
    /// Tips TipKit reports as invalidated (`Tip.status`).
    var invalidatedIDs: Set<String> = []
    /// How many times the center asked for a tip's status.
    var statusReads = 0
    /// TipKit's count of skip-button donations (`Tips.Event.donations`).
    var skipTaps = 0
    var resetError: Error?
    var configureError: Error?

    var driver: TipKitDriver {
        TipKitDriver(
            resetDatastore: { [unowned self] in entries.append("reset"); if let resetError { throw resetError } },
            hideAllTips: { [unowned self] in entries.append("hide") },
            configure: { [unowned self] immediate in
                entries.append("configure(\(immediate ? "immediate" : "daily"))")
                if let configureError { throw configureError }
            },
            invalidate: { [unowned self] tip, reason in
                let name = reason == .displayCountExceeded ? "displayCountExceeded"
                    : reason == .actionPerformed ? "actionPerformed" : "\(reason)"
                entries.append("invalidate(\(tip.id), \(name))")
            },
            donate: { [unowned self] event in entries.append("donate(\(event))") },
            setGateOpen: { [unowned self] open in entries.append("gate(\(open))") },
            setPlayingShowFollowed: { [unowned self] followed in entries.append("followed(\(followed))") },
            setEligible: { [unowned self] tip, eligible in entries.append("eligible(\(tip), \(eligible))") },
            isInvalidated: { [unowned self] tip in statusReads += 1; return invalidatedIDs.contains(tip.id) },
            skipTapCount: { [unowned self] in skipTaps })
    }
}

private struct RetiredBySkipTip: YourPodsTip {
    var id: String { "test.skip" }
    var title: Text { Text(verbatim: "Skip") }
    var tipRules: [Rule] { #Rule(TipEventStore.skipButtonTapped) { $0.donations.count >= 3 } }
    var tipActions: [Action] { Tips.Action(id: "test.action", title: "Test") }
    static var retiredBy: Set<TipFeature> { [.perShowSkipDistance] }
    static var countedEvents: Set<TipEvent> { [.skipButtonTapped] }
}

private struct RetiredBySpeedTip: YourPodsTip {
    var id: String { "test.speed" }
    var title: Text { Text(verbatim: "Speed") }
    static var retiredBy: Set<TipFeature> { [.perShowSpeed] }
}

private struct RetiredBySoundTip: YourPodsTip {
    var id: String { "test.sound" }
    var title: Text { Text(verbatim: "Sound") }
    static var retiredBy: Set<TipFeature> { [.perShowSoundOption] }
}

private struct RetiredBySettingsTip: YourPodsTip {
    var id: String { "test.settings" }
    var title: Text { Text(verbatim: "Settings") }
    static var retiredBy: Set<TipFeature> { [.podcastSettingsOpened] }
}

private struct RetiredByAutoSleepTip: YourPodsTip {
    var id: String { "test.autoSleep" }
    var title: Text { Text(verbatim: "Auto sleep") }
    static var retiredBy: Set<TipFeature> { [.automaticSleepTimer] }
}

/// Counts reads of the tip showing ledger's key, the one `data(forKey:)` read `SettingsManager` makes for it.
private final class LedgerReadCountingDefaults: UserDefaults {
    // Concurrency-safety: written and read only on the main actor by `TipsCenterTests`.
    nonisolated(unsafe) private(set) var ledgerReads = 0
    override func data(forKey defaultName: String) -> Data? {
        if defaultName == "tipShowingLedger" { ledgerReads += 1 }
        return super.data(forKey: defaultName)
    }
}
