import Foundation

// The pure core of contextual tips. No TipKit import: the TipKit layer is built on these types, and
// they stay testable without a TipKit datastore.

// MARK: - Gate

/// The three facts that decide whether any tip may appear right now.
struct TipsGateInputs: Equatable, Sendable {
    /// The listener's Settings switch (`SettingsManager.tipsEnabled`).
    var tipsEnabled: Bool
    /// Onboarding is finished, so a tip never competes with the first-run flow.
    var onboardingComplete: Bool
    /// CarPlay is connected: nothing but the driving UI may ask for attention.
    var carPlayConnected: Bool

    /// Open means tips may show: enabled, onboarded, and not in the car.
    var isOpen: Bool { tipsEnabled && onboardingComplete && !carPlayConnected }
}

// MARK: - Launch mode

/// How the tips system starts for this launch.
enum TipsLaunchMode: Equatable, Sendable {
    /// A normal launch: TipKit is configured with its daily display frequency.
    case normal
    /// Configured, with every tip hidden. For driving the UI without a tip in the way.
    case hidden
    /// Configured with no frequency limit, so a UI check sees each tip at once.
    case immediate
    /// TipKit is never configured: a test host without an explicit mode, where donations and invalidations are safe no-ops.
    case unconfigured

    /// Reads `-YourPodsTips hidden|immediate` from the launch arguments. An explicit, readable argument wins even in a
    /// test host. Anything else (no argument, a trailing flag with no value, an unknown word) is no argument: a test host
    /// is then `.unconfigured` and everything else `.normal`.
    static func resolve(arguments: [String], isTestHost: Bool) -> TipsLaunchMode {
        if let flag = arguments.firstIndex(of: "-YourPodsTips"), arguments.indices.contains(flag + 1) {
            switch arguments[flag + 1] {
            case "hidden": return .hidden
            case "immediate": return .immediate
            default: break
            }
        }
        return isTestHost ? .unconfigured : .normal
    }
}

// MARK: - Thresholds

/// How much use makes a tip eligible, and how long it may show. Each number is stated here once, as a plain `Int`.
///
/// TipKit's `#Rule(event) { $0.donations.count >= N }` accepts only an integer literal, so a rule repeats its number as a
/// literal. A guard test compares each such literal with the constant of the same meaning, so this stays the one place
/// to change a threshold.
enum TipThresholds {
    /// Skip-button taps (either direction) before the per-show skip-distance tip.
    static let skipTaps = 3
    /// Speed picks before the "this speed is for this episode" tip.
    static let speedPicks = 1
    /// Trim Silence or Volume Boost toggles before the sound-options tip.
    static let soundToggles = 1
    /// Sleep timers started from the sheet before the automatic-sleep-timer tip.
    static let sleepTimersStarted = 2
    /// Visits to a followed show's page before the show-settings tip.
    static let showPageVisits = 2
    /// Followed shows before the new-episode-notifications tip.
    static let notificationsFollowedShows = 3
    /// Followed shows before the groups tip.
    static let groupsFollowedShows = 8
    /// Episodes in Up Next before the arrange-the-queue tip.
    static let upNextEpisodes = 3
    /// Distinct days a tip may show on before it retires for good.
    static let showingDays = 2
}

// MARK: - Placement

/// Whether a tip anchored to a toolbar item is a popover or an inline row.
enum TipPlacement: Equatable, Sendable {
    case popover
    case inline

    /// A toolbar that can collapse an item into overflow has no stable anchor for a popover, so the tip sits inline.
    static func forCollapsibleToolbarItem(toolbarCanCollapse: Bool) -> TipPlacement {
        toolbarCanCollapse ? .inline : .popover
    }

    /// `true` only on iOS 27 and later, where `prioritizeToolbarAction` lets the system move items into overflow.
    /// Always `false` on macOS: `#available(iOS 27, *)` is true there through the wildcard, so it is compiled out.
    static var toolbarCanCollapse: Bool {
        #if os(iOS)
        if #available(iOS 27, *) { return true }
        #endif
        return false
    }
}

// MARK: - Two tips in one pane

/// Two inline tips that share a pane (the player's tips 1 and 3, the Library's tips 6 and 8) take turns, decided before
/// either draws: TipKit's daily frequency does not hold back two tips that become eligible together, and the showing
/// ledger holds the second only after the first has recorded its day, by which time both have drawn.
enum TipSlot {
    /// Whether the second tip's row may be added. Only once the first tip's answer is known (`firstDisplayable` non-nil:
    /// TipKit's for the player pair, tip 6's own verdict for the Library), and then if the first may not show, or waits for another day because a different tip already showed today. The hold
    /// is read only while the first may show: it reads the showing ledger. Not a bare "first not displayable": when the
    /// second shows first, the first then turns displayable but held, and hiding the second would leave the pane empty with
    /// the day spent.
    static func secondMayShow(firstDisplayable: Bool?, firstHeldBack: @autoclosure () -> Bool) -> Bool {
        guard let firstDisplayable else { return false }
        return !firstDisplayable || firstHeldBack()
    }
}

// MARK: - The player's pair (tips 1 and 3)

/// Tip 1's own condition, worked out by the app from what its TipKit rules read: the gate, the followed flag and the
/// skip-press count, and that TipKit has not retired it. TipKit's daily frequency is not in it: the showing ledger's hold
/// stands in for it (`TipSlot`).
enum PerShowSkipTipEligibility {
    static func isEligible(followed: Bool, gateOpen: Bool, invalidated: Bool, skipTaps: Int) -> Bool {
        followed && gateOpen && !invalidated && skipTaps >= TipThresholds.skipTaps
    }
}

/// What the full player's tip slot seeds tip 1's state from: the show playing, whether it is followed, and whether tips are
/// live (TipKit configured, gate open). Any change starts a fresh state, because TipKit lags each of them: it answers its
/// old value for a moment after the write.
struct PlayerTipSlotKey: Hashable, Sendable {
    let show: String?
    let followed: Bool
    let tipsLive: Bool
}

/// What the full player's tip slot knows about tip 1, since it seeded for `key`.
struct SkipTipSlotState: Equatable, Sendable {
    /// What the state was seeded for; it decides nothing once the slot's key has moved on.
    let key: PlayerTipSlotKey
    /// The app's own verdict (`PerShowSkipTipEligibility`), worked out again with each TipKit answer.
    var verdict: Bool
    /// TipKit's latest answer since the seed; nil until it has answered.
    var tipKitDisplayable: Bool?
    /// TipKit has said tip 1 may show since the seed, so a later false from it is a real change.
    var tipKitHasShownIt: Bool

    init(key: PlayerTipSlotKey, verdict: Bool, tipKitDisplayable: Bool? = nil, tipKitHasShownIt: Bool = false) {
        self.key = key
        self.verdict = verdict
        self.tipKitDisplayable = tipKitDisplayable
        self.tipKitHasShownIt = tipKitHasShownIt
    }

    /// Folds in a TipKit answer, with the verdict worked out again when it arrived.
    mutating func tipKitSaid(_ shown: Bool, verdict: Bool) {
        tipKitDisplayable = shown
        if shown { tipKitHasShownIt = true }
        self.verdict = verdict
    }
}

/// The full player's slot for tips 1 and 3.
enum PlayerTipSlot {
    /// Whether tip 1 takes the slot, so tip 3's row stays out; nil (tip 3 waits) until the slot has seeded for `current`:
    /// a new show, a follow or unfollow, or tips going live or off.
    ///
    /// TipKit's own answer cannot decide it alone: just after the followed flag or the gate is written it reads its old
    /// value for a moment (simulator probe, iOS 27.2: false after the write and a yield, true by 50 ms), tip 3's row
    /// mounted, and TipKit then drew both. So TipKit's true always takes the slot, and until TipKit has shown tip 1 the
    /// app's verdict decides; once TipKit has shown it, its false (closed, retired, tips off) frees the slot. A verdict that
    /// says no lets tip 3 in at once, as TipKit's false did before.
    static func skipTipTakesTheSlot(_ state: SkipTipSlotState?, current: PlayerTipSlotKey) -> Bool? {
        guard let state, state.key == current else { return nil }
        if state.tipKitDisplayable == true { return true }
        if state.tipKitHasShownIt { return false }
        return state.verdict
    }
}

// MARK: - Day key

/// The calendar day a tip showed on, as the key the ledger stores.
enum TipDay {
    /// `yyyy-MM-dd` for `date` in `calendar` (its time zone decides where midnight falls).
    static func key(for date: Date, calendar: Calendar) -> String {
        let parts = calendar.dateComponents([.year, .month, .day], from: date)
        return String(format: "%04d-%02d-%02d", parts.year ?? 0, parts.month ?? 0, parts.day ?? 0)
    }
}

// MARK: - Showing ledger

/// Which days each tip was shown on. It enforces the two-day cap: a tip retires once it has been shown on
/// `TipThresholds.showingDays` distinct days and today is not one of them.
///
/// It also answers "did a different tip already show today", so only one tip a day reaches the listener.
/// Device-local, stored by `SettingsManager.tipShowingLedger`.
struct TipShowingLedger: Codable, Equatable, Sendable {
    /// Tip id to the distinct days (`TipDay` keys) it was shown on.
    private var days: [String: Set<String>]

    /// No tip has been shown.
    static let empty = TipShowingLedger(days: [:])

    /// The ledger with `day` added to `tipID`'s days. Recording a day it already holds changes nothing.
    func recording(tipID: String, day: String) -> TipShowingLedger {
        var next = self
        next.days[tipID, default: []].insert(day)
        return next
    }

    /// Whether `tipID` has used its days and `today` is a new one. A tip shown on its last day stays eligible all that day.
    func shouldRetire(tipID: String, today: String) -> Bool {
        guard let shown = days[tipID] else { return false }
        return shown.count >= TipThresholds.showingDays && !shown.contains(today)
    }

    /// Whether any tip other than `tipID` was shown on `day`.
    func anyOtherTipShown(on day: String, except tipID: String) -> Bool {
        days.contains { $0.key != tipID && $0.value.contains(day) }
    }
}

// MARK: - Per-show settings in use

/// Which per-show settings the listener has already set, read from every followed show's `PodcastSettings`.
/// A tip about a feature the listener has already used is retired, not shown.
struct ShowSettingsUsage: Equatable, Sendable {
    /// Some show has its own skip-forward or skip-back distance.
    let hasSkipDistance: Bool
    /// Some show has its own playback speed.
    let hasSpeed: Bool
    /// Some show has its own Trim Silence or Volume Boost choice, on or off.
    let hasSoundOption: Bool
    /// Some show carries a listening-profile override that Podcast Settings sets: a skip distance, speed, sound option,
    /// AutoPilot mode or auto-download choice.
    ///
    /// `notificationsEnabled` is deliberately absent: "All Podcasts" in Settings writes it onto every show at once
    /// (`PodcastManager.enableNotificationsForAllPodcasts()`), so it says nothing about the listener opening a show's
    /// settings. `PodcastSettings.hasOverrides` is not used either: it also counts `markedPlayedBefore`.
    let hasListeningProfileOverride: Bool

    /// A `nil` entry is a show with no settings.
    init(_ settings: [PodcastSettings?]) {
        let shows = settings.compactMap { $0 }
        hasSkipDistance = shows.contains { $0.skipForwardSeconds != nil || $0.skipBackwardSeconds != nil }
        hasSpeed = shows.contains { $0.playbackSpeed != nil }
        hasSoundOption = shows.contains { $0.trimSilence != nil || $0.volumeBoost != nil }
        hasListeningProfileOverride = hasSkipDistance || hasSpeed || hasSoundOption
            || shows.contains { $0.autoQueueMode != nil || $0.autoDownloadNewEpisodes != nil }
    }
}

// MARK: - Verdicts

/// What a tip's own condition says right now, for tips whose condition is worked out from app state rather than counted.
enum TipVerdict: Equatable, Sendable {
    /// Not yet: the tip may become eligible later.
    case notYet
    /// The tip may show.
    case eligible
    /// The feature is in use (or can no longer be used): the tip is retired for good.
    case retire
}

// MARK: - Reset

/// When "Show Tips Again" takes effect.
enum TipsReset {
    /// `true`: there is no live reset. `Tips.resetDatastore()` throws once TipKit is configured, so a reset applies
    /// at the next launch, before `configure`. The Settings footer says so (`settings.tips.footer.nextLaunch`).
    static let appliesAtNextLaunch = true
}

// MARK: - Features and events

/// A feature a tip is about. Using the feature retires the tip that teaches it.
enum TipFeature: Hashable, Sendable {
    case perShowSkipDistance
    case perShowSpeed
    case perShowSoundOption
    case podcastSettingsOpened
    case automaticSleepTimer
    case newEpisodeNotifications
    case upNextArranged
    case groups
}

/// A discrete action the listener takes, counted toward a tip's threshold.
enum TipEvent: Hashable, Sendable {
    case skipButtonTapped
    case speedPicked
    case soundOptionToggled
    case sleepTimerStartedFromSheet
    case showPageVisited
}
