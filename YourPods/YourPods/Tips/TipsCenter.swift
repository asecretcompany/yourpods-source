import Foundation
import OSLog
import TipKit

/// Every call the app makes into TipKit, as replaceable closures. `.live` is TipKit; tests pass a recorder, so no unit
/// test configures TipKit or writes its process-wide parameters.
@MainActor
struct TipKitDriver {
    var resetDatastore: () throws -> Void
    var hideAllTips: () -> Void
    var configure: (_ immediate: Bool) throws -> Void
    var invalidate: (_ tip: any YourPodsTip, _ reason: Tips.InvalidationReason) -> Void
    var donate: (_ event: TipEvent) -> Void
    var setGateOpen: (_ open: Bool) -> Void
    var setPlayingShowFollowed: (_ followed: Bool) -> Void
    var setEligible: (_ tip: TipEligibility, _ eligible: Bool) -> Void
    /// Whether TipKit has retired `tip` for good (`Tip.status`, a synchronous read).
    var isInvalidated: (_ tip: any YourPodsTip) -> Bool
    /// How many skip-button presses TipKit holds (`Tips.Event.donations`, a synchronous read), for tip 1's verdict.
    var skipTapCount: () -> Int

    static var live: TipKitDriver {
        TipKitDriver(
            resetDatastore: { try Tips.resetDatastore() },
            hideAllTips: { Tips.hideAllTipsForTesting() },
            configure: { immediate in
                // Local only: the default location in the app's own container, no app group, no CloudKit (spike P1).
                try Tips.configure([.displayFrequency(immediate ? .immediate : .daily),
                                    .datastoreLocation(.applicationDefault)])
            },
            invalidate: { tip, reason in tip.invalidate(reason: reason) },
            donate: { event in TipEventStore.event(for: event).sendDonation() },
            setGateOpen: { open in TipInputs.gateOpen = open },
            setPlayingShowFollowed: { followed in TipInputs.playingShowIsFollowed = followed },
            setEligible: { tip, eligible in
                switch tip {
                case .notifications: NotificationsTip.isEligible = eligible
                case .upNext: UpNextGesturesTip.isEligible = eligible
                case .groups: GroupsTip.isEligible = eligible
                }
            },
            isInvalidated: { tip in
                if case .invalidated = tip.status { return true }
                return false
            },
            skipTapCount: { TipEventStore.skipButtonTapped.donations.count })
    }
}

/// A tip whose eligibility its screen works out (from the library, the queue or the system's notification permission) and
/// hands to `TipsCenter.setEligible(_:_:)`, which writes the tip's own parameter once TipKit is configured.
enum TipEligibility: Hashable, Sendable, CaseIterable {
    case notifications
    case upNext
    case groups
}

/// Whether tips are live: TipKit configured and the gate open. Observable, for a view whose decision starts over when tips
/// go live or stop (the full player's tip slot, `PlayerTipSlotKey`). Written only when it changes, by the gate's own write.
@MainActor
@Observable
final class TipsLive {
    private(set) var isOpen = false

    fileprivate func set(_ open: Bool) {
        guard open != isOpen else { return }
        isOpen = open
    }
}

/// Turns app state into TipKit traffic: configures TipKit once per launch, keeps the gate parameter in step with the
/// Settings switch, onboarding and CarPlay, retires tips whose feature is in use or whose two days are spent, and
/// handles "Don't Show Tips".
///
/// Nothing reaches TipKit until `configureOnce` has configured it. A test host is never configured
/// (`TipsLaunchMode.unconfigured`), so tips stay off there. None of this runs on a playback tick: every entry point is
/// a launch step, a discrete state change, or a control's action.
@MainActor
final class TipsCenter {
    /// The app's center. Bound to the app's settings in `YourPodsApp.init`, configured by the root `.task`.
    static let shared = TipsCenter(settings: nil)

    private static let logger = Logger(subsystem: "com.yourpods", category: "tips")

    private var settings: SettingsManager?
    private let driver: TipKitDriver
    private let catalog: @MainActor () -> [any YourPodsTip]
    /// Per center: the shared center is the process's one, so a second Mac window's root `.task` configures nothing.
    private let configureClaim = LaunchOnce()

    /// What the gate parameter is computed from.
    private(set) var gateInputs: TipsGateInputs
    /// Whether tips are live, observably; follows the gate as written to TipKit.
    let live = TipsLive()
    /// The mode `configureOnce` was given; nil until it has run.
    private(set) var launchMode: TipsLaunchMode?
    /// Whether TipKit was configured. False in a test host, and after a configure that threw.
    private(set) var isConfigured = false
    /// The library's per-show settings as last read. Kept so a read that arrives before TipKit is configured still counts.
    private(set) var lastLibraryUsage: ShowSettingsUsage?

    private var appliedLibraryUsage: ShowSettingsUsage?
    private var gateWritten: Bool?
    private var playingShowFollowed = false
    private var playingShowFollowedWritten: Bool?
    private var eligibility: [TipEligibility: Bool] = [:]
    private var eligibilityWritten: [TipEligibility: Bool] = [:]
    /// Events every tip that counts them has retired. Only ever grows within a launch: a retired tip stays retired until
    /// "Show Tips Again", which applies at the next launch.
    private var retiredEvents: Set<TipEvent> = []

    init(settings: SettingsManager?, driver: TipKitDriver = .live,
         catalog: @escaping @MainActor () -> [any YourPodsTip] = { YourPodsTipCatalog.all }) {
        self.settings = settings
        self.driver = driver
        self.catalog = catalog
        gateInputs = TipsGateInputs(tipsEnabled: settings?.tipsEnabled ?? true,
                                    onboardingComplete: settings?.hasCompletedOnboarding ?? false,
                                    carPlayConnected: false)
    }

    /// The launch mode for this process: `-YourPodsTips hidden|immediate` if given, else unconfigured in a test host and
    /// normal everywhere else. The app passes exactly this to `configureOnce`.
    static func launchModeForThisProcess(arguments: [String] = ProcessInfo.processInfo.arguments) -> TipsLaunchMode {
        TipsLaunchMode.resolve(arguments: arguments, isTestHost: NSClassFromString("XCTestCase") != nil)
    }

    /// Gives the center the app's settings before the launch task runs, so the Settings switch and "Don't Show Tips" work
    /// from the first frame.
    func bind(settings: SettingsManager) {
        self.settings = settings
        gateInputs.tipsEnabled = settings.tipsEnabled
        gateInputs.onboardingComplete = settings.hasCompletedOnboarding
    }

    // MARK: - Launch

    /// Configures TipKit for this launch, once. Order matters:
    /// 1. A pending "Show Tips Again" resets the datastore, which TipKit allows only before `configure` (spike R1/R2),
    ///    and clears the showing ledger with it.
    /// 2. `configure`; a failure leaves tips off for this launch.
    /// 3. Tips whose two days are spent are retired, before the gate opens: every tip's first rule is the gate, so none
    ///    can be shown before it is retired.
    /// 4. The gate and the other parameters are written, and feature use that arrived first is applied.
    func configureOnce(settings: SettingsManager, mode: TipsLaunchMode, carPlayConnected: Bool) {
        guard configureClaim.claim() else {
            Self.logger.debug("⟦TIPS⟧ configure skipped: already ran in this process")
            return
        }
        bind(settings: settings)
        gateInputs.carPlayConnected = carPlayConnected
        launchMode = mode
        guard mode != .unconfigured else {
            Self.logger.info("⟦TIPS⟧ not configured: a test host without -YourPodsTips; tips stay off")
            return
        }
        if settings.tipsResetPending {
            do {
                try driver.resetDatastore()
                settings.tipShowingLedger = .empty
                settings.tipsResetPending = false
                Self.logger.info("⟦TIPS⟧ datastore reset (Show Tips Again)")
            } catch {
                Self.logger.error("⟦TIPS⟧ datastore reset failed; asked again next launch: \(String(describing: error), privacy: .public)")
            }
        }
        if mode == .hidden { driver.hideAllTips() }
        do {
            try driver.configure(mode == .immediate)
        } catch {
            Self.logger.error("⟦TIPS⟧ configure failed; no tips this launch: \(String(describing: error), privacy: .public)")
            return
        }
        isConfigured = true
        Self.logger.info("⟦TIPS⟧ configured mode=\(String(describing: mode), privacy: .public)")
        retireSpentTips(now: .now)
        writeGate(force: true)
        writePlayingShowFollowed()
        for tip in TipEligibility.allCases { writeEligibility(tip) }
        applyAutomaticSleepTimer(isOn: settings.sleepTimerAutoEnabled)
        if let lastLibraryUsage { applyLibraryState(lastLibraryUsage) }
    }

    private func retireSpentTips(now: Date) {
        guard let settings else { return }
        let ledger = settings.tipShowingLedger
        let today = TipDay.key(for: now, calendar: .current)
        for tip in catalog() where ledger.shouldRetire(tipID: tip.id, today: today) {
            Self.logger.info("⟦TIPS⟧ retired at launch: \(tip.id, privacy: .public) has had its days")
            invalidate(tip, reason: .displayCountExceeded)
        }
    }

    // MARK: - The gate

    /// The Settings switch. Also what "Don't Show Tips" and "Show Tips Again" turn.
    func setTipsEnabled(_ on: Bool) {
        if let settings {
            settings.tipsEnabled = on
        } else {
            Self.logger.error("⟦TIPS⟧ setTipsEnabled(\(on, privacy: .public)) before settings were bound; the switch was not saved")
        }
        gateInputs.tipsEnabled = on
        writeGate()
    }

    func setOnboardingComplete(_ done: Bool) {
        gateInputs.onboardingComplete = done
        writeGate()
    }

    /// Nothing but the driving UI asks for attention while CarPlay is connected.
    func setCarPlayConnected(_ connected: Bool) {
        guard connected != gateInputs.carPlayConnected else { return }
        gateInputs.carPlayConnected = connected
        writeGate()
    }

    /// "Show Tips Again": TipKit's datastore can be reset only before it is configured, so the next launch does it.
    /// Turns tips back on now.
    func requestHistoryReset() {
        settings?.tipsResetPending = true
        setTipsEnabled(true)
    }

    private func writeGate(force: Bool = false) {
        let open = gateInputs.isOpen
        guard isConfigured, force || open != gateWritten else { return }
        gateWritten = open
        driver.setGateOpen(open)
        live.set(open)
    }

    // MARK: - Use

    /// Counts a discrete action toward the tips that wait for it. Nothing is donated while the gate is closed (tips off,
    /// onboarding not done, CarPlay), nor once every tip that counts the event has retired: TipKit keeps each donation, and
    /// before iOS 26 has no cap. Called from playback controls, so it stays a few comparisons and no I/O.
    func record(_ event: TipEvent) {
        guard isConfigured else {
            Self.logger.debug("⟦TIPS⟧ donation skipped: TipKit not configured")
            return
        }
        guard gateInputs.isOpen, !retiredEvents.contains(event) else { return }
        let counting = catalog().filter { type(of: $0).countedEvents.contains(event) }
        guard counting.contains(where: { !driver.isInvalidated($0) }) else {
            retiredEvents.insert(event)
            Self.logger.info("⟦TIPS⟧ \(String(describing: event), privacy: .public) no longer donated: no tip that counts it can show")
            return
        }
        driver.donate(event)
    }

    /// Retires, for good, every tip about `feature`: the listener has found it.
    func featureUsed(_ feature: TipFeature) {
        guard isConfigured else {
            Self.logger.debug("⟦TIPS⟧ feature use not sent: TipKit not configured")
            return
        }
        for tip in catalog() where type(of: tip).retiredBy.contains(feature) {
            invalidate(tip, reason: .actionPerformed)
        }
    }

    func setPlayingShowFollowed(_ followed: Bool) {
        playingShowFollowed = followed
        writePlayingShowFollowed()
    }

    private func writePlayingShowFollowed() {
        guard isConfigured, playingShowFollowed != (playingShowFollowedWritten ?? false) else { return }
        playingShowFollowedWritten = playingShowFollowed
        driver.setPlayingShowFollowed(playingShowFollowed)
    }

    /// Whether `tip`'s own condition holds, as its screen worked it out. Kept, so a screen that decides before TipKit is
    /// configured is applied once it is; written to TipKit only when it changes.
    func setEligible(_ tip: TipEligibility, _ eligible: Bool) {
        eligibility[tip] = eligible
        writeEligibility(tip)
    }

    private func writeEligibility(_ tip: TipEligibility) {
        let eligible = eligibility[tip] ?? false
        guard isConfigured, eligible != (eligibilityWritten[tip] ?? false) else { return }
        eligibilityWritten[tip] = eligible
        driver.setEligible(tip, eligible)
    }

    /// The library's per-show settings: a per-show setting already in use retires the tip that teaches it.
    func applyLibraryState(_ usage: ShowSettingsUsage) {
        lastLibraryUsage = usage
        guard isConfigured, usage != appliedLibraryUsage else { return }
        appliedLibraryUsage = usage
        if usage.hasSkipDistance { featureUsed(.perShowSkipDistance) }
        if usage.hasSpeed { featureUsed(.perShowSpeed) }
        if usage.hasSoundOption { featureUsed(.perShowSoundOption) }
        if usage.hasListeningProfileOverride { featureUsed(.podcastSettingsOpened) }
    }

    /// New-episode notifications turned on anywhere (Settings, the tip, sync) retire tip 6, whether or not the Library is
    /// on screen to work out its verdict.
    /// Whether TipKit has retired `tip` for good. False while TipKit is not configured.
    func isInvalidated(_ tip: any YourPodsTip) -> Bool {
        isConfigured && driver.isInvalidated(tip)
    }

    /// Tip 1's own condition for the player's tip slot (`PlayerTipSlot`), from the gate, TipKit's status and TipKit's
    /// count of skip presses. False while TipKit is not configured. Synchronous reads; called from the slot's task, never
    /// from a body.
    func perShowSkipTipVerdict(followed: Bool) -> Bool {
        guard isConfigured else { return false }
        return PerShowSkipTipEligibility.isEligible(followed: followed, gateOpen: gateInputs.isOpen,
                                                    invalidated: driver.isInvalidated(PerShowSkipTip()),
                                                    skipTaps: driver.skipTapCount())
    }

    func applyNewEpisodeNotifications(isOn: Bool) {
        if isOn { featureUsed(.newEpisodeNotifications) }
    }

    func applyAutomaticSleepTimer(isOn: Bool) {
        if isOn { featureUsed(.automaticSleepTimer) }
    }

    // MARK: - Actions and showings

    /// Consumes the actions every tip shares. True for "Don't Show Tips", which turns every tip off (the tip itself stays
    /// eligible for when tips come back); false for anything else, which the tip's host handles.
    func handleAction(id: String) -> Bool {
        guard id == TipActionID.dontShowTips else { return false }
        Self.logger.info("⟦TIPS⟧ Don't Show Tips: tips turned off")
        setTipsEnabled(false)
        return true
    }

    /// Records the day `tip` was on screen, for the two-day cap. A tip seen on two days is retired on the third instead of
    /// recorded (the backstop to the launch sweep), and a tip held back because another showed today records nothing.
    func tipBecameVisible(_ tip: some YourPodsTip, now: Date) {
        guard isConfigured else {
            Self.logger.debug("⟦TIPS⟧ \(tip.id, privacy: .public) shown while TipKit is not configured; day not recorded")
            return
        }
        guard let settings else {
            Self.logger.error("⟦TIPS⟧ \(tip.id, privacy: .public) shown before settings were bound; day not recorded")
            return
        }
        let today = TipDay.key(for: now, calendar: .current)
        let ledger = settings.tipShowingLedger
        guard !ledger.shouldRetire(tipID: tip.id, today: today) else {
            Self.logger.info("⟦TIPS⟧ \(tip.id, privacy: .public) shown on a third day; retired")
            invalidate(tip, reason: .displayCountExceeded)
            return
        }
        guard !isHeldBack(tipID: tip.id, today: today, in: ledger) else {
            Self.logger.info("⟦TIPS⟧ \(tip.id, privacy: .public) held back: another tip showed today; no day recorded")
            return
        }
        settings.tipShowingLedger = ledger.recording(tipID: tip.id, day: today)
    }

    /// Whether `tipID` must wait for another day because a different tip already showed today. One tip a day: TipKit's
    /// daily frequency holds back an inline tip after a popover, but not a popover after an inline tip, nor two that become
    /// eligible together (`TipKitLiveTests`, iOS 27.2), so the ledger decides, and the first tip to show today keeps the
    /// day. Never under `-YourPodsTips immediate`, which shows each tip at once for checking.
    func isHeldBack(tipID: String, now: Date) -> Bool {
        guard let settings else { return false }
        return isHeldBack(tipID: tipID, today: TipDay.key(for: now, calendar: .current), in: settings.tipShowingLedger)
    }

    private func isHeldBack(tipID: String, today: String, in ledger: TipShowingLedger) -> Bool {
        launchMode != .immediate && ledger.anyOtherTipShown(on: today, except: tipID)
    }

    /// Whether `tipID` has had its days, so it is retired whenever it next tries to show.
    func isRetired(tipID: String, now: Date) -> Bool {
        settings?.tipShowingLedger.shouldRetire(tipID: tipID, today: TipDay.key(for: now, calendar: .current)) ?? false
    }

    private func invalidate(_ tip: any YourPodsTip, reason: Tips.InvalidationReason) {
        guard isConfigured else {
            Self.logger.debug("⟦TIPS⟧ invalidation of \(tip.id, privacy: .public) skipped: TipKit not configured")
            return
        }
        driver.invalidate(tip, reason)
    }
}
