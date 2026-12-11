import Foundation
import Observation
import os

/// One library podcast, as the store sees it. Built by the app from `PodcastManager.subscriptions`.
struct UltraLibraryEntry {
    let url: String
    let title: String
}

/// What an Ultra call was doing, so `handle(_:startedIn:context:)` knows where a refusal belongs.
enum UltraCallContext: Sendable, Equatable {
    /// A background read (`refresh`, `loadFeed`, `loadEpisode`): a refusal is logged, never shown.
    case read
    /// A tap on one episode's unlock; the key is the subject's first key.
    case unlock(UltraEpisodeKey)
    /// A follow or unfollow of one podcast, by feed key.
    case follow(feedKey: String)
    /// A showcase call: the list read when the key is nil, else a read of that listed feed.
    case showcase(feedKey: String?)
}

/// One one-off source pick: which kind it is for, and the episode key it was made under (`UltraStore.sourceChoices`).
struct UltraSourceChoiceKey: Hashable, Sendable {
    let kind: UltraSourceKind
    let key: UltraEpisodeKey
}

/// The one Ultra fetcher and the one Ultra cache, in memory only, with three exceptions: the device's seen record
/// (`seen`) is JSON in `UserDefaults` under `ultraSeen_<account>`, in Ultra-only mode the feed keys the listener
/// chose to use Ultra on are a string list under `ultraChosenFeeds_<account>`, and the advisory is copied to
/// `SettingsManager.lastUltraAdvisory` for Settings' Ultra-only row, a copy that never feeds the store's own advisory. Nothing here touches SwiftData, disk files or the
/// app-group container. Part I: enablement, the poll's three reads, and the single error handler. Part II adds the
/// per-podcast and per-episode reads, unlock and follow.
@MainActor @Observable
final class UltraStore {

    // MARK: Collaborators (injected; the API is resolved per call and never cached, so a profile switch re-points it)

    private let resolveAPI: () -> (any UltraAPI)?
    private let libraryProvider: () -> [UltraLibraryEntry]
    private let connectivity: () -> Bool
    private let podcastSettings: (String) -> PodcastSettings?
    private let settingsManager: SettingsManager
    private let subscriptionManager: SubscriptionManager
    private let defaults: UserDefaults
    private let now: () -> Date
    /// The notice lifetime's clock, injected so no test waits in real time and a `Views/Ultra` file never has to sleep.
    private let sleeper: @Sendable (Duration) async -> Void
    /// Whether a Pro 402 on an Ultra route may record a Pro verdict. That verdict has no account, so `SettingsManager` files it under
    /// the active sync profile's login: right while the Ultra account IS the active profile, wrong in Ultra-only mode, where the active
    /// profile is gPodder or Vault. The app answers `ultraOnlyAccount == nil`; the default is today's behaviour.
    private let recordsTierVerdict: () -> Bool
    /// The store serves an Ultra-only account (the inverse of `recordsTierVerdict`): views read it for the mode's wording.
    var servesUltraOnly: Bool { !recordsTierVerdict() }
    /// The scheduler this store starts (`reevaluate`) and stops (`disable`). The app points its `store` and `refresh`
    /// at this store; the store never does.
    let scheduler: UltraRefreshScheduler

    /// Called when a run that is playing must end: Ultra is off for good (a `reevaluate()` that finds no entry point, or a 402 that
    /// revokes it) or the active account is a different one (the first account a nil-account store learns, the launch seed, is not a change).
    /// The app points it at the run player's `stop()` and the player manager's `dropClipRowsLocally()`.
    ///
    /// Deliberately NOT called from `disable()`: `accountDidChange(to:)` calls `disable()` and then `reevaluate()` on every
    /// `setSyncClient`, and the store ends enabled again, so a hook there would end a topic on any client reinstall.
    @ObservationIgnored var onRunMustEnd: (() -> Void)?

    /// Fired when a row turns ready (the chapters can now read its results), results arrive, a file moves, or Ultra ends (`disable()`
    /// empties the rows). A played mark or a stage refresh is not a change. The app runs the chapters' re-check on it.
    @ObservationIgnored var onFilesChanged: (() -> Void)?

    /// A follow transport failure is stored under this reason word, which every reason reader maps to the generic
    /// "That didn't work. Try again." sentence.
    static let genericFailureReason = "client_failed"
    private static let requestsLimit = 200
    private static let logger = Logger(subsystem: "com.yourpods", category: "ultra")

    // MARK: State

    private(set) var isEnabled: Bool = false
    /// Bumped by every enabling `reevaluate()`, by `disable()` and by `accountDidChange(to:)`. Every async write and every
    /// `handle` carries the epoch it started in and is dropped when it differs.
    private(set) var epoch: Int = 0
    /// The Ultra account's email (`UltraAccountResolver.accountKey`): the active YourPods profile's username or the Ultra-only
    /// account's, lowercased; nil under a gPodder or Vault profile with no Ultra-only account.
    private(set) var account: String?
    /// The last session answer and the email it was for, lowercased. Kept across `disable()`, so the input that arrived
    /// first is still there when the other arrives. Memory only for the store: every change that names an account is also remembered on
    /// this device (`SettingsManager.lastUltraAdvisory`) for Settings' Ultra-only row alone. The store reads that copy only to compare
    /// before writing and to forget it; it never feeds this advisory, enablement or any request.
    @ObservationIgnored private(set) var advisory: (isUltra: Bool, account: String?) = (false, nil) {
        didSet { rememberAdvisory() }
    }
    private(set) var credits: UltraCredits?
    /// The newest requests first, at most 200.
    private(set) var requests: [UltraRequest] = []
    private(set) var follows: [UltraFollow] = []
    /// The requests read has answered since the last `disable()`. An empty answer counts.
    private(set) var requestsLoaded: Bool = false
    /// The follows read has answered since the last `disable()`. An empty answer counts.
    private(set) var followsLoaded: Bool = false
    /// A request id a notice's Open hands to the page.
    private(set) var requestToOpen: String?
    /// Counts the Opens handed to the page. The page keys its open task on this, never on `requestToOpen`: that task clears the id it
    /// takes, and a task that edits its own id is cancelled and restarted. It only grows (a disable does not reset it), and the same id
    /// again is a new Open. Observed, because the page's task id reads it.
    private(set) var openToken: Int = 0
    /// Whether any episode sheet is registered open. Read by the notice banner, which holds back its 8-second clock while a sheet covers
    /// the root. Stored and observed, unlike `openSheets` (the map is not observed, so a computed `!openSheets.isEmpty` would never redraw
    /// the banner); written only where it flips. Like `openSheets`, a disable keeps it.
    private(set) var hasOpenSheet: Bool = false
    /// The adopted requests keyed by their guid key and, when present, their enclosure key.
    private(set) var requestIndex: [UltraEpisodeKey: UltraRequest] = [:]
    private(set) var rateLimitedUntil: Date?
    /// The latest `Retry-After` seen on `/requests` while a request is processing; nil otherwise.
    private(set) var pollAfterSec: Int?
    /// The last unlock tap per episode, keyed by the subject's first key. Declared here because `handle` writes it;
    /// Part II adds the actions that read and set it.
    private(set) var attempts: [UltraEpisodeKey: UltraAttempt] = [:]
    /// The last follow refusal reason word per feed key. Declared here because `handle` writes it (Part II clears it
    /// on the next tap for that feed).
    private(set) var followRefusal: [String: String] = [:]

    /// What this device has announced and opened for the active account, or nil before the first read on this device. Read from
    /// `defaults` once, where Ultra is enabled (`reevaluate()`), and written there only when a plan or `markOpened` changes it.
    private(set) var seen: UltraSeenRecord?
    /// The banner's queue, head first. Emptied by `disable()`, so one account's notices never show on another.
    private(set) var notices: [UltraNotice] = []
    /// A ready result this device has not opened. Stored, never computed over `requests`: a computed property would make the tab
    /// badge's view observe the whole 200-row list. Recomputed where the plan runs and in `markOpened`, written only when it flips.
    private(set) var hasNew: Bool = false
    /// How long the head notice stays on screen.
    static let noticeLifetime: Duration = .seconds(8)
    /// The episode sheets that are open, by the token each sheet registered with. UI state, like the web's per-tab `open`: kept by
    /// `disable()` (a client reinstall runs it while a sheet may be open) and never persisted. A token set, not a count, so a repeated
    /// `onAppear` (a Mac window re-show) is idempotent and an `onDisappear` removes exactly its own.
    @ObservationIgnored private var openSheets: [UUID: UltraSubject] = [:]
    /// The last sequence number stamped on a queued notice. It only grows, so no notice id is ever reused, `disable()` included.
    @ObservationIgnored private var noticeSeq = 0

    /// Computed over the injected closure (`NetworkMonitor.isConnected` in the app); views read connectivity here.
    var isConnected: Bool { connectivity() }
    /// True while `rateLimitedUntil` is in the future.
    var isRateLimited: Bool {
        guard let until = rateLimitedUntil else { return false }
        return until > now()
    }

    init(api: @escaping () -> (any UltraAPI)?,
         library: @escaping () -> [UltraLibraryEntry],
         isConnected: @escaping () -> Bool,
         podcastSettings: @escaping (String) -> PodcastSettings? = { _ in nil },
         settingsManager: SettingsManager,
         subscriptionManager: SubscriptionManager,
         scheduler: UltraRefreshScheduler,
         defaults: UserDefaults = .standard,
         now: @escaping () -> Date = Date.init,
         sleep: @escaping @Sendable (Duration) async -> Void = { try? await Task.sleep(for: $0) },
         recordsTierVerdict: @escaping () -> Bool = { true }) {
        self.resolveAPI = api
        self.libraryProvider = library
        self.connectivity = isConnected
        self.podcastSettings = podcastSettings
        self.settingsManager = settingsManager
        self.subscriptionManager = subscriptionManager
        self.scheduler = scheduler
        self.defaults = defaults
        self.now = now
        self.sleeper = sleep
        self.recordsTierVerdict = recordsTierVerdict
    }

    // MARK: Enablement

    /// Records the last `/auth/session` answer and the email it was for, then re-evaluates. Every session answer is a new
    /// moment to ask the showcase list (`refreshShowcase`).
    func advisoryDidChange(isUltra: Bool, account: String?) {
        advisory = (isUltra, account?.lowercased())
        showcaseGeneration += 1
        reevaluate()
    }

    /// Forgets the advisory remembered on this device when it is `account`'s: that account's profile was removed. The advisory in
    /// memory is left as it is.
    func forgetRememberedAdvisory(account: String) {
        guard settingsManager.forgetLastUltraAdvisory(account: account) else {
            Self.logger.debug("⟦ULTRA⟧ remembered advisory kept: it is not the removed account's")
            return
        }
        Self.logger.notice("⟦ULTRA⟧ remembered advisory forgotten for a removed account")
    }

    /// Keeps `advisory` on this device for `UltraModeCoordinator.settingsState`, written only when it differs. An
    /// advisory that names no account (a session answer without an email, or a 402 while memory names none, as on a fresh launch)
    /// leaves the record alone: it cannot say whose answer it is, and must not touch another account's.
    private func rememberAdvisory() {
        guard let account = advisory.account else {
            Self.logger.debug("⟦ULTRA⟧ remembered advisory left alone: the advisory names no account")
            return
        }
        let remembered = settingsManager.lastUltraAdvisory
        guard remembered?.isUltra != advisory.isUltra || remembered?.account != account else { return }
        settingsManager.lastUltraAdvisory = (isUltra: advisory.isUltra, account: account)
    }

    /// Records the active account, then disables (new epoch, everything one account fetched dropped) and re-evaluates. A different
    /// account also drops the showcase list and its cache (the same client installed again keeps them).
    func accountDidChange(to account: String?) {
        let normalized = account?.lowercased()
        let previous = self.account
        let accountChanged = previous != normalized
        let wasEnabled = isEnabled
        if accountChanged {
            self.account = normalized
            clearShowcase(replacedAnAccount: previous != nil)
        }
        disable()
        reevaluate()
        // A run that belongs to the old account, or to a flag that did not survive, must end. The same client installed again
        // (disable, then enabled once more) is neither: the run goes on. Nor is the first account of a store whose account is
        // still nil, which is the launch seed: no run exists under a nil account (`isEnabled` needs a non-nil advisory account
        // equal to the store's), and ending nothing keeps what the app restored (the clip rows in Up Next, which `onRunMustEnd`
        // drops). A sign-out (X to nil) and a switch (X to Y) still end it.
        if (accountChanged && previous != nil) || (wasEnabled && !isEnabled) { endRun() }
    }

    /// Recomputes the enablement predicate from current state: enables (new epoch, scheduler started) or disables.
    func reevaluate() {
        let advisoryApplies = advisory.isUltra && advisory.account != nil && advisory.account == account
        guard UltraEntryPoint.isVisible(hasUltraAPI: resolveAPI() != nil, ultraAdvisory: advisoryApplies) else {
            let wasEnabled = isEnabled
            disable()
            if wasEnabled { endRun() }
            return
        }
        // Before the store turns (or stays) on: a mode that changed since it last was empties it, so nothing read under the other mode
        // carries over. A disabled store holds nothing, so the off branch above need not ask.
        adoptMode()
        epoch += 1
        if !isEnabled { isEnabled = true }
        scheduler.start()
        let stored = storedSeen()
        if seen != stored { seen = stored }
        loadChosenFeeds()
        Self.logger.notice("⟦ULTRA⟧ enabled epoch=\(self.epoch, privacy: .public)")
    }

    /// Turns Ultra off and forgets everything except `isConnected`, `account` and `advisory`.
    func disable() {
        let wasEnabled = isEnabled
        if isEnabled { isEnabled = false }
        epoch += 1
        scheduler.stop()
        if credits != nil { credits = nil }
        if !requests.isEmpty { requests = [] }
        if !follows.isEmpty { follows = [] }
        if requestsLoaded { requestsLoaded = false }
        if followsLoaded { followsLoaded = false }
        if requestToOpen != nil { requestToOpen = nil }
        if !requestIndex.isEmpty { requestIndex = [:] }
        if pollAfterSec != nil { pollAfterSec = nil }
        if rateLimitedUntil != nil { rateLimitedUntil = nil }
        if !attempts.isEmpty { attempts = [:] }
        if !followRefusal.isEmpty { followRefusal = [:] }
        // The stored record stays in `defaults` and `openSheets` stays as it is; only what one account's session showed goes.
        if !notices.isEmpty { notices = [] }
        if seen != nil { seen = nil }
        if hasNew { hasNew = false }
        // Part II: cancel the in-flight reads and empty what they would have filled.
        for read in readTasks.values { read.task.cancel() }
        if !readTasks.isEmpty { readTasks = [:] }
        if !feeds.isEmpty { feeds = [:] }
        if !episodes.isEmpty { episodes = [:] }
        if !aliases.isEmpty { aliases = [:] }
        if !followBusy.isEmpty { followBusy = [] }
        if !attemptMarkerEpoch.isEmpty { attemptMarkerEpoch = [:] }
        if !followMarkerEpoch.isEmpty { followMarkerEpoch = [:] }
        // What this session knew the listener chose goes with the rest; `reevaluate()` reads the stored part again.
        if !chosenFeedKeys.isEmpty { chosenFeedKeys = [] }
        confirmedFeedKeys = []
        storedChosenFeedKeys = nil
        if wasEnabled { Self.logger.notice("⟦ULTRA⟧ disabled epoch=\(self.epoch, privacy: .public)") }
    }

    /// Hands `id` to the page: a notice's Open leaves the request here for the page to open. A later Open replaces an earlier one. Dropped while Ultra is off, so no id outlives a disable.
    func requestOpen(id: String) {
        guard isEnabled else {
            Self.logger.debug("⟦ULTRA⟧ request handed to the page dropped: Ultra is off id=\(id, privacy: .public)")
            return
        }
        if requestToOpen != id { requestToOpen = id }
        openToken += 1
        Self.logger.notice("⟦ULTRA⟧ request handed to the page id=\(id, privacy: .public)")
    }

    /// The request id a notice's Open left for the page, which is cleared as it is returned: it opens once.
    func takeRequestToOpen() -> String? {
        guard let id = requestToOpen else { return nil }
        requestToOpen = nil
        return id
    }

    // MARK: Reads

    /// One round of the three reads every poll tick needs: `/requests`, `/credits` and `/follows`.
    func refresh() async {
        guard isEnabled, let api = resolveAPI() else { return }
        let started = epoch
        let limit = Self.requestsLimit
        async let requestsRead = Self.read { try await api.requests(limit: limit) }
        async let creditsRead = Self.read { try await api.credits() }
        async let followsRead = Self.read { try await api.follows() }
        let requestsOutcome = await requestsRead
        let creditsOutcome = await creditsRead
        let followsOutcome = await followsRead
        guard epoch == started, !Task.isCancelled else {
            Self.logger.debug("⟦ULTRA⟧ refresh dropped: started in epoch \(started, privacy: .public), now \(self.epoch, privacy: .public)")
            return
        }
        // Failures go to the one handler first: a disabling 402 in any read empties the store, and nothing of this
        // round may be adopted after that. Each read fails independently of the other two.
        if case .failure(let error) = requestsOutcome { handle(error, startedIn: started) }
        if case .failure(let error) = creditsOutcome { handle(error, startedIn: started) }
        if case .failure(let error) = followsOutcome { handle(error, startedIn: started) }
        guard epoch == started else { return }
        if case .success(let answer) = requestsOutcome {
            adopt(requests: answer)
            if !requestsLoaded { requestsLoaded = true }
        }
        if case .success(let answer) = creditsOutcome, credits != answer { credits = answer }
        if case .success(let answer) = followsOutcome {
            if follows != answer { follows = answer }
            choose(Self.feedKeys(answer.map(\.feedUrl)))
            if !followsLoaded { followsLoaded = true }
        }
        planNotices()
    }

    // MARK: The seen record and the notice queue

    /// The key the record lives under: one per account, like `ultraPlayedOutbox_<account>`.
    static func seenKey(account: String) -> String { "ultraSeen_\(account)" }

    /// Forgets what this device keeps for `account` in the store: its seen record and its chosen feeds, stored and, when
    /// the store is on for this account, in memory. The stored record goes whichever account the store is on. The store then turns off and asks again whether it may be
    /// on (`disable()`, `reevaluate()`) only when it is on for `account`: for another account (or none) it is left as it is, with the
    /// rows its own session loaded. Not `accountDidChange(to:)`: that drops the showcase list, which is not the account's history.
    func forgetDeviceState(account: String) {
        defaults.removeObject(forKey: Self.seenKey(account: account))
        defaults.removeObject(forKey: Self.chosenFeedsKey(account: account))
        Self.logger.notice("⟦ULTRA⟧ seen record forgotten for an account")
        guard self.account == account else { return }
        disable()
        reevaluate()
    }

    /// The active account's stored record. A missing key, no account or a record that does not decode reads as nil.
    private func storedSeen() -> UltraSeenRecord? {
        guard let account else { return nil }
        guard let data = defaults.data(forKey: Self.seenKey(account: account)) else { return nil }
        do {
            return try JSONDecoder().decode(UltraSeenRecord.self, from: data)
        } catch {
            Self.logger.error("⟦ULTRA⟧ seen record unreadable, starting without one: \(error.localizedDescription)")
            return nil
        }
    }

    /// Keeps `record` in memory and in `defaults`. Callers have already checked that it differs from `seen`.
    private func keep(_ record: UltraSeenRecord) {
        seen = record
        guard let account else {
            Self.logger.debug("⟦ULTRA⟧ seen record kept in memory only: no account")
            return
        }
        do {
            defaults.set(try JSONEncoder().encode(record), forKey: Self.seenKey(account: account))
        } catch {
            Self.logger.error("⟦ULTRA⟧ seen record not written: \(error.localizedDescription)")
        }
    }

    /// The keys of every open sheet, and the key each is filed under when the store holds it under another.
    private func openKeys() -> Set<UltraEpisodeKey> {
        var keys: Set<UltraEpisodeKey> = []
        for subject in openSheets.values { keys.formUnion(Self.keys(of: subject, aliases: aliases)) }
        return keys
    }

    private static func keys(of subject: UltraSubject, aliases: [UltraEpisodeKey: UltraEpisodeKey]) -> Set<UltraEpisodeKey> {
        var keys = Set(subject.keys)
        for key in subject.keys { if let target = aliases[key] { keys.insert(target) } }
        return keys
    }

    /// Runs once the requests, follows and allowance have all answered: plans, records first, then queues the notices. Recording first
    /// means a notice that fails to draw is never shown again.
    private func planNotices() {
        // The badge follows the requests as the rows do, so it does not wait for the allowance or the follows (the web's `useUltraHasNew`).
        defer { updateHasNew() }
        guard requestsLoaded, followsLoaded, let credits else {
            Self.logger.debug("⟦ULTRA⟧ notices not planned yet: requests=\(self.requestsLoaded, privacy: .public) follows=\(self.followsLoaded, privacy: .public) allowance=\(self.credits != nil, privacy: .public)")
            return
        }
        let plan = UltraSeen.plan(seen: seen, requests: requests, follows: follows, periodStart: credits.periodStart, openKeys: openKeys())
        if plan.next != seen { keep(plan.next) }
        let queued = UltraSeen.notices(for: plan, refillAt: credits.refillAt)
        for notice in queued { enqueue(notice) }
        if !queued.isEmpty {
            Self.logger.notice("⟦ULTRA⟧ notices queued count=\(queued.count, privacy: .public) queue=\(self.notices.count, privacy: .public)")
        }
    }

    /// Stamps `notice` with the next sequence number and queues it. A ready (or collapsed ready) notice joins a ready (or collapsed)
    /// notice at the tail of the queue, so a banner that is not on screen does not pile up one entry per read: the two become one
    /// `readyMany` with the summed count, keeping the tail's sequence number and so its id. The head is never merged into: it is the
    /// notice on screen, and its expiry task was started for it as it is.
    private func enqueue(_ notice: UltraNotice) {
        if notices.count > 1, let tail = notices.last, let added = Self.readyCount(of: notice), let held = Self.readyCount(of: tail) {
            notices[notices.count - 1] = .readyMany(count: held + added, seq: tail.seq)
            return
        }
        noticeSeq += 1
        notices.append(notice.stamped(noticeSeq))
    }

    private static func readyCount(of notice: UltraNotice) -> Int? {
        switch notice {
        case .ready: return 1
        case .readyMany(let count, _): return count
        case .failed, .paused: return nil
        }
    }

    private func updateHasNew() {
        let value = requests.contains { UltraSeen.isNew(seen: seen, request: $0) }
        if hasNew != value { hasNew = value }
    }

    /// True for a ready result this device has not opened (the page's "New" word).
    func isNew(_ request: UltraRequest) -> Bool {
        UltraSeen.isNew(seen: seen, request: request)
    }

    /// An episode sheet is on screen. The same token again changes nothing.
    func sheetOpened(_ subject: UltraSubject, token: UUID) {
        if openSheets[token] != subject { openSheets[token] = subject }
        if !hasOpenSheet { hasOpenSheet = true }
    }

    /// The sheet that registered with `token` is gone. An unknown token changes nothing.
    func sheetClosed(token: UUID) {
        openSheets[token] = nil
        if hasOpenSheet && openSheets.isEmpty { hasOpenSheet = false }
    }

    /// The sheet of `subject`'s episode is open: its ready requests are no longer New. Writes only when the record changes.
    func markOpened(_ subject: UltraSubject) {
        guard isEnabled else {
            Self.logger.debug("⟦ULTRA⟧ markOpened skipped: Ultra is off")
            return
        }
        guard let next = UltraSeen.markOpened(seen: seen, requests: requests, keys: Self.keys(of: subject, aliases: aliases)),
              next != seen else { return }
        keep(next)
        updateHasNew()
    }

    /// Drops the head notice (Dismiss, or Open after it has been acted on).
    func dismissNotice() {
        if !notices.isEmpty { notices.removeFirst() }
    }

    /// Waits `noticeLifetime` on the injected sleeper, then drops the head if it is still `notice`. A cancelled task (the banner went away)
    /// makes the sleeper return at once, and the notice must then stay.
    func expireNotice(_ notice: UltraNotice) async {
        await sleeper(Self.noticeLifetime)
        guard !Task.isCancelled else {
            Self.logger.debug("⟦ULTRA⟧ notice expiry cancelled: it stays")
            return
        }
        guard notices.first == notice else { return }
        notices.removeFirst()
    }

    /// One Ultra read reported as a value, so the three reads of `refresh()` run under `async let` and fail independently.
    private nonisolated static func read<T: Sendable>(_ work: @Sendable () async throws -> T) async -> Result<T, Error> {
        do { return .success(try await work()) } catch { return .failure(error) }
    }

    /// Adopts the `/requests` answer: the list (newest first, at most 200), the index built from it, and the poll delay.
    private func adopt(requests answer: UltraRequestsAnswer) {
        let previous = requests
        let newest = Array(answer.requests.prefix(Self.requestsLimit))
        let processingCount = newest.filter { $0.state == .processing }.count
        if requests != newest {
            requests = newest
            Self.logger.notice("⟦ULTRA⟧ requests adopted count=\(newest.count, privacy: .public) processing=\(processingCount, privacy: .public)")
        }
        let unkeyed = Self.requestsWithoutFeedKey(in: newest)
        if unkeyed > 0 {
            Self.logger.debug("⟦ULTRA⟧ \(unkeyed, privacy: .public) request rows have a feed URL with no feed key and were skipped")
        }
        let index = Self.makeIndex(of: newest)
        if requestIndex != index { requestIndex = index }
        choose(Self.feedKeys(newest.map(\.feedUrl)))
        // Stale failures first, then request rows: a failure whose request left the list is stale; then each row moves the matching entry, so a card goes from
        // working to ready without a podcast read.
        var nextEpisodes = episodes
        Self.dropUnlistedFailures(of: previous, listed: index, listIsShort: (answer.listedCount ?? answer.requests.count) < Self.requestsLimit,
                                  aliases: aliases, from: &nextEpisodes)
        nextEpisodes = Self.merge(requests: newest, into: nextEpisodes, aliases: aliases)
        if nextEpisodes != episodes { episodes = nextEpisodes }
        let delay = processingCount > 0 ? answer.retryAfterSec : nil
        if pollAfterSec != delay { pollAfterSec = delay }
    }

    /// How many of `requests` have a feed URL with no feed key. The index and the merge skip such a row.
    static func requestsWithoutFeedKey(in requests: [UltraRequest]) -> Int {
        requests.filter { UltraFeedKey.key($0.feedUrl) == nil }.count
    }

    /// Every request under its guid key and, when it has an enclosure URL, its audio key, each under the request's own
    /// feed key. A request whose feed URL has no feed key is skipped. The first request for a key wins: the
    /// list is newest first.
    private static func makeIndex(of requests: [UltraRequest]) -> [UltraEpisodeKey: UltraRequest] {
        var index: [UltraEpisodeKey: UltraRequest] = [:]
        for request in requests {
            for key in episodeKeys(of: request) where index[key] == nil { index[key] = request }
        }
        return index
    }

    // MARK: Request rows

    /// Merges the request list into the episode index, as the web's `refresh()` does with `fromRequest` and `putEpisode`. `requests`
    /// is newest first, as the server sends it, and is applied oldest first, so the newest request for an episode is the one that
    /// stands. A row sets ONLY `state`, `stage`, `delayed`, `reason`, `charged` and `cacheHit`. `state`, `stage`, `delayed` and
    /// `reason` come from the row with nil included, so a ready entry does not keep the stage it had. A nil `charged` or `cacheHit`
    /// never erases a known one, because the ready card may draw only `charged`. Results (summary, key points, topics,
    /// moments, generation, the file URLs) come only from `loadEpisode`, so a row never replaces or erases one. The entry is found by
    /// the row's own guid key and audio key, each directly or through `aliases`, and every entry found is updated. A row that finds
    /// none gets a minimal state under its own keys. No library lookup is involved, so a row for a podcast that is not in the library
    /// merges like any other.
    static func merge(requests: [UltraRequest], into episodes: [UltraEpisodeKey: UltraEpisodeState],
                      aliases: [UltraEpisodeKey: UltraEpisodeKey]) -> [UltraEpisodeKey: UltraEpisodeState] {
        var merged = episodes
        for request in requests.reversed() {
            let keys = episodeKeys(of: request)
            var homes: [UltraEpisodeKey] = []
            for key in keys {
                let home = merged[key] != nil ? key : aliases[key]
                if let home, merged[home] != nil, !homes.contains(home) { homes.append(home) }
            }
            if homes.isEmpty {
                let minimal = minimalState(for: request)
                for key in keys { merged[key] = minimal }
            } else {
                for home in homes {
                    if let held = merged[home] { merged[home] = applying(request, to: held) }
                }
            }
        }
        return merged
    }

    /// The row's guid key and, when it has an enclosure URL, its audio key, each under the request's own feed key. Empty when
    /// the request's feed URL has no feed key.
    private static func episodeKeys(of request: UltraRequest) -> [UltraEpisodeKey] {
        UltraSeen.requestKeys(request)
    }

    /// `row` with the six fields a request sets, taken from the request. Nothing else is copied or cleared.
    private static func applying(_ request: UltraRequest, to row: UltraEpisodeState) -> UltraEpisodeState {
        var next = row
        next.state = request.state
        next.stage = request.stage
        next.delayed = request.delayed
        next.reason = request.reason
        next.charged = request.charged ?? row.charged      // a nil never erases a known charge
        next.cacheHit = request.cacheHit ?? row.cacheHit
        return next
    }

    /// What a row alone says: its identity (guid and enclosure, the web's `fromRequest`) and the six fields. No result field.
    private static func minimalState(for request: UltraRequest) -> UltraEpisodeState {
        UltraEpisodeState(guid: request.guid, enclosureUrl: request.enclosureUrl, state: request.state, stage: request.stage,
                          delayed: request.delayed, estimatedCredits: nil, reason: request.reason, generation: nil, language: nil,
                          measuredDurationSec: nil, contentLength: nil, summary: nil, keyPoints: nil, moments: nil,
                          transcriptUrl: nil, chaptersUrl: nil, charged: request.charged, cacheHit: request.cacheHit)
    }

    // MARK: Stale failures

    /// A stale failure: a `failed` entry that holds no results.
    private static func isStaleFailure(_ held: UltraEpisodeState) -> Bool { held.state == .failed && held.generation == nil }

    /// The sync contract duties 2 and 3: an entry this account held as unlocked (ready, processing or failed, results or not). An
    /// `available` or `unavailable` row was never this account's unlock.
    private static func wasUnlocked(_ held: UltraEpisodeState) -> Bool { [.ready, .processing, .failed].contains(held.state) }

    /// Removes the entry held for any of `keys` that `drops` picks, directly or through `aliases`, under every key it is stored by.
    /// True when something was removed.
    private static func dropHeld(for keys: [UltraEpisodeKey], feedKey: String,
                                 from index: inout [UltraEpisodeKey: UltraEpisodeState],
                                 aliases: [UltraEpisodeKey: UltraEpisodeKey],
                                 where drops: (UltraEpisodeState) -> Bool) -> Bool {
        var removed = false
        for key in keys {
            let stored = index[key] != nil ? key : aliases[key]
            guard let stored, let held = index[stored], drops(held) else { continue }
            for gone in answerKeys(feedKey: feedKey, row: held) + [stored] { index[gone] = nil }
            removed = true
        }
        return removed
    }

    /// A request the previous round listed and this one does not. A request counts as still listed when ANY of its keys is in the new
    /// index, so a newer request for the same episode keeps the entry (and merges into it).
    /// - In a list SHORTER than the limit asked for, nothing was pushed off its end: the request is gone (an Ultra history purge, made
    ///   here or elsewhere), and the episode's unlock goes with it, ready, processing or failed.
    /// - In a full list it may only have been pushed off the end: only a stale failure without results goes (the server turns a
    ///   released failed request into "absent from the list" once its episode is queued or ready again).
    private static func dropUnlistedFailures(of previous: [UltraRequest], listed: [UltraEpisodeKey: UltraRequest], listIsShort: Bool,
                                             aliases: [UltraEpisodeKey: UltraEpisodeKey],
                                             from index: inout [UltraEpisodeKey: UltraEpisodeState]) {
        for request in previous {
            let keys = episodeKeys(of: request)
            guard let feedKey = UltraFeedKey.key(request.feedUrl), !keys.contains(where: { listed[$0] != nil }) else { continue }
            if dropHeld(for: keys, feedKey: feedKey, from: &index, aliases: aliases,
                        where: listIsShort ? Self.wasUnlocked : Self.isStaleFailure) {
                Self.logger.notice("⟦ULTRA⟧ entry dropped: its request is no longer listed (short list: \(listIsShort, privacy: .public))")
            }
        }
    }

    // MARK: Failures

    /// The single interpretation of an Ultra call's failure. `startedEpoch` is the epoch the call began in: `showcaseEpoch` for a
    /// `.showcase` call, `epoch` for every other.
    func handle(_ error: Error, startedIn startedEpoch: Int, context: UltraCallContext = .read) {
        // A showcase call is "no showcase this session" when it fails, whatever the shape: it never revokes the advisory,
        // never disables Ultra and never records a Pro verdict. Every branch returns here, before the switch below.
        if case .showcase(let feedKey) = context {
            guard startedEpoch == showcaseEpoch else {
                Self.logger.debug("⟦ULTRA⟧ showcase handle dropped: started in showcase epoch \(startedEpoch, privacy: .public), now \(self.showcaseEpoch, privacy: .public)")
                return
            }
            switch error as? YourPodsProError {
            case .ultraRequired?, .subscriptionRequired?:
                if let feedKey {
                    dropShowcaseReads { $0 == feedKey }
                    Self.logger.notice("⟦ULTRA⟧ showcase feed dropped after a refusal")
                } else {
                    emptyShowcase()
                    Self.logger.notice("⟦ULTRA⟧ showcase list refused: no showcase this session")
                }
            default:
                if feedKey == nil {
                    // A list read that failed without a refusal (offline, 5xx, undecodable) is no showcase this session too, and says so.
                    emptyShowcase()
                    Self.logger.notice("⟦ULTRA⟧ showcase list failed: no showcase this session")
                } else {
                    Self.logger.notice("⟦ULTRA⟧ showcase read failed: kept")
                }
            }
            return
        }
        // `startedEpoch`, not `epoch`: the parameter must not shadow the stored property, or this guard is always true.
        guard startedEpoch == epoch else {
            Self.logger.debug("⟦ULTRA⟧ handle dropped: started in epoch \(startedEpoch, privacy: .public), now \(self.epoch, privacy: .public)")
            return
        }
        if let proError = error as? YourPodsProError {
            switch proError {
            case .ultraRequired:
                Self.logger.notice("⟦ULTRA⟧ Ultra 402 (requiredTier ultra): advisory revoked, store disabled")
                revokeAdvisoryAndDisable()
                return
            case .subscriptionRequired:
                // Pro lapsed: the server's first gate. This one IS a Pro verdict, but it has no account, so it is
                // filed under the active profile's login: skipped in Ultra-only mode, where that login is not this account's.
                if recordsTierVerdict() {
                    Self.logger.notice("⟦ULTRA⟧ Pro 402 on an Ultra route: Pro verdict false, store disabled")
                    settingsManager.recordProVerdict(isPro: false)
                } else {
                    Self.logger.notice("⟦ULTRA⟧ Pro 402 on an Ultra route: store disabled; no Pro verdict filed for the active profile (Ultra-only)")
                }
                revokeAdvisoryAndDisable()
                return
            case .ultraCreditsExhausted(let refusal):
                adoptAllowanceRefusal(refusal, context: context)
                return
            case .rateLimited(let seconds):
                let until = now().addingTimeInterval(TimeInterval(seconds))
                if rateLimitedUntil != until { rateLimitedUntil = until }
                Self.logger.notice("⟦ULTRA⟧ rate limited for \(seconds, privacy: .public) s")
                // The 429 body is plain text with no reason, and the web draws the generic failed card for it. Only an unlock records
                // it, and only on that episode's attempt. A read stays a limit only; a follow gets its own generic word in `setFollowing`.
                if case .unlock = context { record(failureReason: nil, in: context) }
                return
            default:
                break
            }
        } else if let refusal = error as? UltraRefusal {
            Self.logger.notice("⟦ULTRA⟧ refused status=\(refusal.status, privacy: .public) reason=\(refusal.reason, privacy: .public)")
            record(failureReason: refusal.reason, in: context)
            return
        }
        // Transport, cancellation, `.unauthorized`, `.serverError`, anything else: memory is kept.
        Self.logger.error("⟦ULTRA⟧ call failed: \(error.localizedDescription)")
        record(failureReason: nil, in: context)
    }

    /// An Ultra 402 or a Pro 402 on an Ultra route: the session's advisory is no longer true, so both copies of it are
    /// cleared and the store disables (memory emptied, scheduler stopped). The store does not re-ask `/auth/session` itself. While
    /// RevenueCat still shows the `ultra` entitlement, the offer model (`UltraOfferModel`) may post the session once on the next Settings
    /// appearance or return to the foreground (at most once a minute), and the server's answer there decides.
    private func revokeAdvisoryAndDisable() {
        let wasEnabled = isEnabled
        subscriptionManager.revokeUltraAdvisory()
        advisory.isUltra = false
        disable()
        if wasEnabled { endRun() }
    }

    /// Tells the app a run that is playing must end (`onRunMustEnd`). Called where enablement settles off or the account changes,
    /// never from `disable()` (see `onRunMustEnd`).
    private func endRun() {
        onRunMustEnd?()
    }

    /// The allowance refusal: an unlock's attempt carries it, and the refusal's balance replaces the loaded one. Nothing is
    /// disabled, no verdict is recorded, no paywall follows.
    private func adoptAllowanceRefusal(_ refusal: UltraCreditsRefusal, context: UltraCallContext) {
        if case .unlock(let key) = context {
            let next = UltraAttempt(submitting: false, refusal: .allowance(refusal), answer: attempts[key]?.answer)
            if attempts[key] != next { attempts[key] = next }
        }
        if let balance = refusal.balance, var current = credits, current.balance != balance {
            current.balance = balance
            credits = current
        }
        Self.logger.notice("⟦ULTRA⟧ allowance refusal needed=\(refusal.needed.map { String($0) } ?? "nil", privacy: .public)")
    }

    /// Where a refusal or failure belongs: an unlock's attempt, a follow's refusal word, or (for a read) nowhere.
    /// A nil reason is a transport or unknown failure: the attempt reads as the generic failure, a follow stores
    /// `genericFailureReason`.
    private func record(failureReason reason: String?, in context: UltraCallContext) {
        switch context {
        case .read:
            return
        case .unlock(let key):
            let next = UltraAttempt(submitting: false, refusal: .reason(reason), answer: attempts[key]?.answer)
            if attempts[key] != next { attempts[key] = next }
        case .follow(let feedKey):
            let word = reason ?? Self.genericFailureReason
            if followRefusal[feedKey] != word { followRefusal[feedKey] = word }
        case .showcase:
            return
        }
    }

    // MARK: - Part II: feed and episode reads, unlock, follow

    private(set) var feeds: [String: UltraFeedEpisodes] = [:]
    /// Every write that turns a row ready, brings its results, moves a file, or empties the rows tells `onFilesChanged`. No awaits and
    /// no store calls here: the observer runs inside the write.
    private(set) var episodes: [UltraEpisodeKey: UltraEpisodeState] = [:] {
        didSet {
            guard let hook = onFilesChanged else { return }
            if Self.fileSignature(oldValue) != Self.fileSignature(episodes) { hook() }
        }
    }
    private(set) var aliases: [UltraEpisodeKey: UltraEpisodeKey] = [:]
    private(set) var followBusy: Set<String> = []
    /// The epoch each outstanding unlock and follow call began in, kept beside its marker (`attempts[key].submitting`,
    /// `followBusy`). A call releases only a marker that is its own: after `disable()` and a re-enable, a late call from the
    /// old session must not clear the marker a newer call set for the same key.
    @ObservationIgnored private var attemptMarkerEpoch: [UltraEpisodeKey: Int] = [:]
    @ObservationIgnored private var followMarkerEpoch: [String: Int] = [:]
    // `attempts` and `followRefusal` are Part I's (its `handle` writes them): not redeclared here.

    /// One registry of in-flight reads: each key's read, with the `id` that tells a finished read from the one that replaced it.
    private typealias ReadRegistry = [String: (id: Int, task: Task<Void, Never>)]

    /// The one in-flight read per key. `id` tells a finished read from the one that replaced it after a `disable()`.
    @ObservationIgnored private var readTasks: ReadRegistry = [:]
    @ObservationIgnored private var readSeq = 0

    /// Runs `work` as the read for `key` in `registry` (Ultra's `readTasks` unless a caller names the showcase's). A caller that
    /// arrives while it is running joins it and sends nothing.
    private func once(_ key: String, in registry: ReferenceWritableKeyPath<UltraStore, ReadRegistry> = \.readTasks,
                      _ work: @escaping @MainActor () async -> Void) async {
        if let running = self[keyPath: registry][key] {
            await running.task.value
            return
        }
        readSeq += 1
        let id = readSeq
        let task = Task { [weak self] in
            await work()
            guard let self, self[keyPath: registry][key]?.id == id else { return }
            self[keyPath: registry][key] = nil
        }
        self[keyPath: registry][key] = (id, task)
        await task.value
    }

    /// Reads one library podcast's states: `GET /ultra/episodes?feedUrl=`. The raw `Podcast.url` comes in;
    /// the store computes the key and refuses a feed that `library()` does not hold, so a browsed podcast's URL never leaves
    /// the device before a tap. `fresh: false` returns what is held; `fresh: true` always asks.
    ///
    /// A showcase feed is the exception: the server named it, so the library check does not apply. With Ultra on it is read
    /// on this path, into Ultra's cache; without Ultra it is read on the showcase path, into the showcase cache.
    func loadFeed(feedUrl: String, fresh: Bool) async {
        guard mayShowResults, let api = resolveAPI() else {
            Self.logger.debug("⟦ULTRA⟧ loadFeed skipped: store not enabled")
            return
        }
        let key = UltraFeedKey.key(feedUrl)
        let showcase = key.map { isShowcase(feedKey: $0) } ?? false
        guard isEnabled else {
            guard let key, showcase else {
                Self.logger.debug("⟦ULTRA⟧ loadFeed skipped: store not enabled and not a showcase feed")
                return
            }
            await loadShowcaseFeed(api: api, feedUrl: feedUrl, feedKey: key, fresh: fresh)
            return
        }
        guard let feedKey = key,
              showcase || libraryProvider().contains(where: { UltraFeedKey.key($0.url) == feedKey }) else {
            Self.logger.debug("⟦ULTRA⟧ loadFeed skipped: the feed is not in the library")
            return
        }
        guard mayAskAboutFeed(feedKey, showcase: showcase) else {
            Self.logger.debug("⟦ULTRA⟧ loadFeed withheld: Ultra-only, and the listener has not used Ultra on this podcast (lists loaded: \(self.requestsLoaded && self.followsLoaded, privacy: .public))")
            return
        }
        if !fresh, feeds[feedKey] != nil { return }
        let started = epoch
        let wireUrl = UltraFeedKey.wireValue(feedUrl)
        await once("feed\n\(started)\n\(feedKey)") { [self] in
            await readFeed(api: api, wireUrl: wireUrl, feedKey: feedKey, started: started)
        }
    }

    private func readFeed(api: any UltraAPI, wireUrl: String, feedKey: String, started: Int) async {
        do {
            let answer = try await api.feedEpisodes(feedUrl: wireUrl)
            guard epoch == started, !Task.isCancelled else {
                Self.logger.debug("⟦ULTRA⟧ feed read dropped: the epoch changed or the call was cancelled")
                return
            }
            var nextEpisodes = episodes
            for row in answer.episodes { Self.put(row, feedKey: feedKey, into: &nextEpisodes) }
            if nextEpisodes != episodes { episodes = nextEpisodes }
            if feeds[feedKey] != answer { feeds[feedKey] = answer }
        } catch {
            handle(error, startedIn: started)
        }
    }

    /// The state an episode is held under: by guid first, then by audio address, each followed through `aliases`. Ultra's
    /// cache first, then the showcase cache.
    func episode(for subject: UltraSubject) -> UltraEpisodeState? {
        Self.held(subject, in: episodes, aliases: aliases) ?? Self.held(subject, in: showcaseEpisodes, aliases: showcaseAliases)
    }

    /// The row one cache holds for `subject`: by guid first, then by audio address, each followed through that cache's aliases.
    private static func held(_ subject: UltraSubject, in rows: [UltraEpisodeKey: UltraEpisodeState],
                             aliases: [UltraEpisodeKey: UltraEpisodeKey]) -> UltraEpisodeState? {
        for key in subject.keys {
            if let hit = rows[key] ?? aliases[key].flatMap({ rows[$0] }) { return hit }
        }
        return nil
    }

    /// What a list row draws for this episode, nil unless the store shows its results (Ultra is on, or the episode's podcast is a
    /// showcase podcast) and the episode is unlocked or being processed. The subject is an autoclosure, built after the cheap
    /// gate: a listener without Ultra or a showcase list pays one flag test per row and never parses a feed key. Rows call this from list
    /// bodies; nothing per tick calls it. The guard is deliberately silent: it fires per visible row for every account without Ultra, so
    /// a log line here would be noise, and the "log every guard" rule does not apply to it.
    func mark(for subject: @autoclosure () -> UltraSubject?) -> UltraMarkState? {
        guard mayShowResults, let subject = subject(), showsResults(for: subject) else { return nil }
        return UltraMarkState.resolve(episode(for: subject))
    }

    /// The subject a read surface may show results for: nil without building it unless `mayShowResults`, then the subject only if
    /// `showsResults(for:)`. For per-row readers, which must not parse a feed key for every account without Ultra. Silent,
    /// like `mark(for:)`: it fires per visible row.
    func resultsSubject(_ subject: @autoclosure () -> UltraSubject?) -> UltraSubject? {
        guard mayShowResults, let subject = subject(), showsResults(for: subject) else { return nil }
        return subject
    }

    /// What the podcast's read said, or nil until it has arrived. Any spelling of the feed URL finds it. Ultra's cache first, then the
    /// showcase cache.
    func feed(forFeedUrl feedUrl: String) -> UltraFeedEpisodes? {
        UltraFeedKey.key(feedUrl).flatMap { feeds[$0] ?? showcaseFeedReads[$0] }
    }

    /// The same, for a caller that already holds the feed key (an `UltraSubject`'s): no URL is parsed.
    func feed(forFeedKey feedKey: String) -> UltraFeedEpisodes? {
        feeds[feedKey] ?? showcaseFeedReads[feedKey]
    }

    /// Reads one episode's state in full (`GET /ultra/episode`), for the results. The caller asks only for
    /// an episode a read or the request list says is ready. Nothing is sent when the results are already held, unless `fresh` is
    /// true: that reads them again whatever is held, for the episode screen's re-read while a re-run of the topics is pending
    /// The answer replaces what is held (`put`), so a flag the server no longer sends goes with it.
    ///
    /// Without Ultra, an episode of a showcase feed is read on the showcase path, into the showcase cache.
    func loadEpisode(_ subject: UltraSubject, fresh: Bool = false) async {
        guard mayShowResults, let api = resolveAPI() else {
            Self.logger.debug("⟦ULTRA⟧ loadEpisode skipped: store not enabled")
            return
        }
        guard isEnabled else {
            guard isShowcase(feedKey: subject.feedKey) else {
                Self.logger.debug("⟦ULTRA⟧ loadEpisode skipped: store not enabled and not a showcase feed")
                return
            }
            await loadShowcaseEpisode(api: api, subject: subject, fresh: fresh)
            return
        }
        guard mayAskAboutEpisode(subject) else {
            Self.logger.debug("⟦ULTRA⟧ loadEpisode withheld: Ultra-only, and the listener has not used Ultra on this episode")
            return
        }
        // Ultra's cache only: a showcase row is held with ratings closed, and must not stand in for the read that opens them.
        if !fresh, let held = Self.held(subject, in: episodes, aliases: aliases), Self.hasResults(held) { return }
        guard let first = subject.keys.first else { return }
        let started = epoch
        await once("episode\n\(started)\n\(first.raw)") { [self] in
            await readEpisode(api: api, subject: subject, started: started)
        }
    }

    private func readEpisode(api: any UltraAPI, subject: UltraSubject, started: Int) async {
        // The vote race: a vote applied after this point is newer than what the read is about to say, so the merge keeps it.
        let voteMark = voteBook?.writeMark
        do {
            let reply = try await api.episode(feedUrl: subject.wireFeedUrl, guid: subject.guid, enclosureUrl: subject.audioUrl)
            guard epoch == started, !Task.isCancelled else {
                Self.logger.debug("⟦ULTRA⟧ episode read dropped: the epoch changed or the call was cancelled")
                return
            }
            guard let answer = reply else {
                Self.logger.debug("⟦ULTRA⟧ episode not unlocked")
                dropStaleFailure(for: subject)
                return
            }
            adopt(answer, for: subject)
            mergeServedVotes(answer.state, subject: subject, readStartedAt: voteMark)
        } catch {
            handle(error, startedIn: started)
        }
    }

    /// `404 not_unlocked` says this account holds no unlock of the episode: a stale failure, and also any
    /// unlock held here (ready, processing or failed, results or not), which a purge made here or elsewhere removed. A row that was never
    /// this account's unlock (available, unavailable) stays.
    private func dropStaleFailure(for subject: UltraSubject) {
        var next = episodes
        guard Self.dropHeld(for: subject.keys, feedKey: subject.feedKey, from: &next, aliases: aliases, where: Self.wasUnlocked) else { return }
        episodes = next
        Self.logger.notice("⟦ULTRA⟧ unlock dropped: the single read answered not_unlocked")
    }

    /// Stores one state answer under the server's keys, aliases the asking row's other keys to it, and adopts the pace of a
    /// processing answer. Every write is equality-guarded, so an answer that changes nothing re-renders nothing.
    /// The aliases go in first: an alias to a key that is not held yet resolves to nothing, and the `episodes` write fires
    /// `onFilesChanged`, whose reader may be asking about a subject that only an alias reaches.
    private func adopt(_ answer: UltraEpisodeAnswer, for subject: UltraSubject) {
        var nextEpisodes = episodes
        var nextAliases = aliases
        Self.put(answer.state, feedKey: subject.feedKey, into: &nextEpisodes)
        Self.alias(subject, answer: answer.state, into: &nextAliases)
        if nextAliases != aliases { aliases = nextAliases }
        if nextEpisodes != episodes { episodes = nextEpisodes }
        if answer.state.state == .processing {
            let pace = answer.retryAfterSec ?? UltraPolling.defaultProcessingSec
            if pollAfterSec != pace { pollAfterSec = pace }
        }
    }

    /// The keys the server knows an answer by: its guid key, and its audio key when it states an enclosure.
    private static func answerKeys(feedKey: String, row: UltraEpisodeState) -> [UltraEpisodeKey] {
        var keys = [UltraEpisodeKey.guid(feedKey: feedKey, guid: row.guid)]
        if let url = row.enclosureUrl, !url.isEmpty { keys.append(.audio(feedKey: feedKey, url: url)) }
        return keys
    }

    /// True for a ready episode whose results (summary, moments, file URLs) have been loaded (web's `hasUltraResults`).
    static func hasResults(_ row: UltraEpisodeState) -> Bool { row.state == .ready && row.generation != nil }

    /// One ready row under the key it is held by: whether it holds results, and where its files are when it does.
    private struct FileSignature: Hashable {
        let key: String
        let hasResults: Bool
        let transcriptUrl: String?
        let chaptersUrl: String?
    }

    /// The ready rows and, for those holding results, where their files are: a row turning ready (the chapters can now read its
    /// results), results arriving, a file moving, and rows going (`disable()`). A played mark or a stage refresh is not a change.
    ///
    /// This covers what the chapters' provider can act on, not only what `ultraFileURL` answers: `prepareUltraFiles` reads a ready
    /// row's results itself, so a poll or a launch that makes a row ready (a list-form row, no results yet) is the moment to ask again.
    private static func fileSignature(_ rows: [UltraEpisodeKey: UltraEpisodeState]) -> Set<FileSignature> {
        var signature = Set<FileSignature>()
        for (key, row) in rows where row.state == .ready {
            let held = hasResults(row)
            signature.insert(FileSignature(key: key.raw, hasResults: held,
                                           transcriptUrl: held ? row.transcriptUrl : nil, chaptersUrl: held ? row.chaptersUrl : nil))
        }
        return signature
    }

    /// Writes one state object under the keys the server holds it by. A ready row without results (the list form) never
    /// replaces one that has them (web's `putEpisode`).
    private static func put(_ row: UltraEpisodeState, feedKey: String, into index: inout [UltraEpisodeKey: UltraEpisodeState]) {
        for key in answerKeys(feedKey: feedKey, row: row) {
            if let held = index[key], hasResults(held), row.state == .ready, !hasResults(row) { continue }
            index[key] = row
        }
    }

    /// Points each of the asking row's own keys that the answer is not stored under at the answer's guid key, so a later read
    /// of the server's entry shows through (a copy would freeze).
    private static func alias(_ subject: UltraSubject, answer: UltraEpisodeState, into aliases: inout [UltraEpisodeKey: UltraEpisodeKey]) {
        let held = answerKeys(feedKey: subject.feedKey, row: answer)
        guard let target = held.first else { return }
        for rowKey in subject.keys where !held.contains(rowKey) { aliases[rowKey] = target }
    }

    /// The last unlock tap for this episode, held under the subject's first key (its guid key when it has a guid).
    func attempt(for subject: UltraSubject) -> UltraAttempt? {
        subject.keys.first.flatMap { attempts[$0] }
    }

    /// Unlocks one episode: `POST /ultra/episodes` with both keys. A second activation while the same episode is
    /// submitting is ignored. The answer is stored under the server's keys, the asking row's other keys are aliased to it, and
    /// the scheduler asks again so the balance and the request list catch up. A ready answer also awaits one more
    /// `GET /ultra/episode` (`rereadEpisode`) before this returns, because the unlock answer never carries `ratingsOpen` or the votes.
    func unlock(_ subject: UltraSubject) async {
        guard isEnabled, let api = resolveAPI() else {
            Self.logger.notice("⟦ULTRA⟧ unlock skipped: store not enabled")
            return
        }
        guard isConnected, !isRateLimited else {
            Self.logger.debug("⟦ULTRA⟧ unlock skipped: offline or rate limited")
            return
        }
        guard let id = subject.keys.first else { return }
        guard attempts[id]?.submitting != true else {
            Self.logger.debug("⟦ULTRA⟧ unlock ignored: this episode is already submitting")
            return
        }
        let started = epoch
        attempts[id] = UltraAttempt(submitting: true, refusal: nil, answer: attempts[id]?.answer)
        attemptMarkerEpoch[id] = started
        choose([subject.feedKey], confirmed: false)   // the tap is the listener's choice of this podcast
        do {
            let answer = try await api.unlock(feedUrl: subject.wireFeedUrl, guid: subject.guid, enclosureUrl: subject.audioUrl)
            guard epoch == started, !Task.isCancelled else {
                releaseAttempt(id, startedIn: started)
                Self.logger.debug("⟦ULTRA⟧ unlock answer dropped: the epoch changed or the call was cancelled")
                return
            }
            adopt(answer, for: subject)
            choose([subject.feedKey])   // answered: the server holds the request too, so the device keeps the choice
            attempts[id] = UltraAttempt(submitting: false, refusal: nil, answer: answer.state)
            attemptMarkerEpoch[id] = nil
            scheduler.kick()
            // The unlock answer never carries `ratingsOpen` or the listener's votes, and a ready answer (a cache hit, or
            // Try again on an episode that is already processed) holds the results, so only a fresh read brings them.
            if answer.state.state == .ready { await rereadEpisode(subject) }
        } catch {
            releaseAttempt(id, startedIn: started)
            guard epoch == started, !Task.isCancelled else {
                Self.logger.debug("⟦ULTRA⟧ unlock failure dropped: the epoch changed or the call was cancelled")
                return
            }
            handle(error, startedIn: started, context: .unlock(id))
            if Self.serverAnswered(error) { scheduler.kick() }
        }
    }

    /// A moment or topic played to its end: sets `played` on it in every state the store holds, so the check shows
    /// at once, before the server has been told. The same state sits under its guid key and its audio key, and an unlock card
    /// holds its answer; each copy is changed and each write is equality-guarded, so an id that names nothing held, or
    /// something already done, writes nothing. The podcast lists (`feeds`) carry no moments and are left alone.
    func markPlayedLocally(clipId: String) {
        var nextEpisodes = episodes
        for (key, state) in episodes {
            if let marked = Self.marking(clipId, in: state) { nextEpisodes[key] = marked }
        }
        if nextEpisodes != episodes { episodes = nextEpisodes }
        var nextAttempts = attempts
        for (key, attempt) in attempts {
            if let answer = attempt.answer, let marked = Self.marking(clipId, in: answer) {
                var changed = attempt
                changed.answer = marked
                nextAttempts[key] = changed
            }
        }
        if nextAttempts != attempts { attempts = nextAttempts }
    }

    /// What a moment or topic played to its end does on the phone, with Ultra on: the check shows at once (`markPlayedLocally`), and the
    /// done mark is recorded into `outbox` and posted (`UltraPlayedOutbox.recordAndSend`). The run player's finish hook calls it.
    ///
    /// An account without Ultra can still play a showcase podcast's moments and topics, read-only: it makes no
    /// `clips/played` mark, so nothing is recorded into the outbox's stored queue, where it would wait to be sent if the account got Ultra
    /// later. The outbox's own drain is gated on the flag as well, which holds a recorded mark back but does not stop it being recorded.
    ///
    /// No check shows for such an account either. `markPlayedLocally` runs first, but it writes only `episodes` and `attempts`, and a
    /// showcase row read without Ultra lives in `showcaseEpisodes`, so that row stays as it was read: nothing is marked, recorded or sent.
    /// Returns the posting task, nil when nothing was recorded, so a test can wait for it.
    @discardableResult
    func clipFinished(_ clipId: String, account: String, outbox: UltraPlayedOutbox?, using api: (any UltraAPI)?) -> Task<Void, Never>? {
        markPlayedLocally(clipId: clipId)
        guard isEnabled else {
            Self.logger.notice("⟦ULTRA⟧ done mark not recorded for \(clipId, privacy: .public): Ultra is off (a free example is read-only)")
            return nil
        }
        return outbox?.recordAndSend(clipId: clipId, account: account, using: api)
    }

    /// `state` with the moment or topic named `clipId` marked played, or nil when it holds no such clip that is not done yet.
    private static func marking(_ clipId: String, in state: UltraEpisodeState) -> UltraEpisodeState? {
        var marked = state
        var changed = false
        if let index = marked.moments?.firstIndex(where: { $0.id == clipId && !$0.played }) {
            marked.moments?[index].played = true
            changed = true
        }
        if let index = marked.topics?.firstIndex(where: { $0.id == clipId && !$0.played }) {
            marked.topics?[index].played = true
            changed = true
        }
        return changed ? marked : nil
    }

    /// A call that ends without an answer still owns its `submitting` marker: clear it, so a card never works forever for a
    /// call nobody awaits. Does nothing when `disable()` already emptied the attempts, so a dropped call never resurrects one,
    /// and does nothing when the marker was set by a newer call (`startedIn` is the epoch this call began in).
    private func releaseAttempt(_ id: UltraEpisodeKey, startedIn started: Int) {
        guard attemptMarkerEpoch[id] == started, var attempt = attempts[id], attempt.submitting else { return }
        attempt.submitting = false
        attempts[id] = attempt
        attemptMarkerEpoch[id] = nil
    }

    /// True when the server saw the call and refused it, so the balance may have moved. A transport failure or a rate limit
    /// is not an answer: nothing to catch up on, and the scheduler must not ask during a limit.
    private static func serverAnswered(_ error: Error) -> Bool {
        if error is UltraRefusal { return true }
        if let pro = error as? YourPodsProError, case .ultraCreditsExhausted = pro { return true }
        return false
    }

    /// Whether this podcast has a follow. Reads `follows` by feed key: the answer that also carries `pausedSince`, the same
    /// source `UltraFollowMath.autoState(follow:)` will take. A paused follow is still a follow. `feeds[...].following` is
    /// kept in step by `setFollowing` but is not consulted.
    func isFollowing(feedUrl: String) -> Bool {
        guard let key = UltraFeedKey.key(feedUrl) else { return false }
        return follows.contains { UltraFeedKey.key($0.feedUrl) == key }
    }

    /// The library as feed key to title, read from the live `library()` closure each time it is asked (a show removed on another device
    /// leaves it at once). Two spellings of one address are one entry and the first title wins; an entry with no feed key is left out. A list
    /// that asks about many podcasts builds it once per body and looks each one up, instead of walking the library per row.
    func libraryIndex() -> [String: String] {
        Dictionary(libraryProvider().compactMap { entry in UltraFeedKey.key(entry.url).map { ($0, entry.title) } },
                   uniquingKeysWith: { first, _ in first })
    }

    /// Whether the library holds this podcast, under any spelling of its feed URL. Views ask the store, never `PodcastManager`, so a Mac
    /// sheet window needs only the `\.ultraStore` key, and the answer is taken at the moment of the tap. One lookup is a plain
    /// scan that stops at the first match; a list that asks about many podcasts uses `libraryIndex()` once instead.
    func isInLibrary(feedUrl: String) -> Bool {
        guard let key = UltraFeedKey.key(feedUrl) else { return false }
        return libraryProvider().contains { UltraFeedKey.key($0.url) == key }
    }

    /// This podcast's entry in the follows list, under any spelling of its feed URL: the answer that also carries `pausedSince`.
    func follow(feedUrl: String) -> UltraFollow? {
        guard let key = UltraFeedKey.key(feedUrl) else { return nil }
        return follows.first { UltraFeedKey.key($0.feedUrl) == key }
    }

    /// Follows or unfollows one podcast: `PUT` or `DELETE /ultra/follows`. Not optimistic: the follow list and the
    /// feed read change when the answer arrives. While an answer is outstanding for the feed key a second activation sends
    /// nothing. Offline and rate limited send nothing either (the switch ignores a tap in both states; it is never `.disabled`).
    /// This action never consults the library: switching on needs the podcast in the library at the tap, which the switch checks
    /// (`UltraFollowGate.shouldSend`), and switching off must always reach the server.
    func setFollowing(feedUrl: String, on: Bool) async {
        guard isEnabled, let api = resolveAPI() else {
            Self.logger.notice("⟦ULTRA⟧ follow skipped: store not enabled")
            return
        }
        guard let feedKey = UltraFeedKey.key(feedUrl) else {
            Self.logger.debug("⟦ULTRA⟧ follow skipped: not a feed URL")
            return
        }
        guard isConnected, !isRateLimited else {
            Self.logger.debug("⟦ULTRA⟧ follow skipped: offline or rate limited")
            return
        }
        guard !followBusy.contains(feedKey) else {
            Self.logger.debug("⟦ULTRA⟧ follow ignored: an answer for this feed is outstanding")
            return
        }
        let started = epoch
        let wireUrl = UltraFeedKey.wireValue(feedUrl)
        if on { choose([feedKey], confirmed: false) }   // turning automatic on is the listener's choice of this podcast
        followBusy.insert(feedKey)
        followMarkerEpoch[feedKey] = started
        if followRefusal[feedKey] != nil { followRefusal[feedKey] = nil }   // cleared by the next tap for that feed
        do {
            var answer: UltraFollow?
            if on {
                answer = try await api.follow(feedUrl: wireUrl)
            } else {
                // `removed: false` means there was nothing to remove: not an error.
                _ = try await api.unfollow(feedUrl: wireUrl)
            }
            guard epoch == started, !Task.isCancelled else {
                releaseFollowBusy(feedKey, startedIn: started)
                Self.logger.debug("⟦ULTRA⟧ follow answer dropped: the epoch changed or the call was cancelled")
                return
            }
            applyFollow(answer, feedKey: feedKey, on: on)
            followBusy.remove(feedKey)
            followMarkerEpoch[feedKey] = nil
            scheduler.kick()
        } catch {
            releaseFollowBusy(feedKey, startedIn: started)
            guard epoch == started, !Task.isCancelled else {
                Self.logger.debug("⟦ULTRA⟧ follow failure dropped: the epoch changed or the call was cancelled")
                return
            }
            handle(error, startedIn: started, context: .follow(feedKey: feedKey))
            // The plain-text 429 reads as the generic failure line too; `handle` stores only the limit.
            if let pro = error as? YourPodsProError, case .rateLimited = pro, isEnabled, followRefusal[feedKey] == nil {
                followRefusal[feedKey] = Self.genericFailureReason
            }
        }
    }

    /// The follow list and the feed read after a follow or unfollow that the server answered.
    private func applyFollow(_ answer: UltraFollow?, feedKey: String, on: Bool) {
        var nextFollows = follows
        if on, let answer {
            if let index = nextFollows.firstIndex(where: { UltraFeedKey.key($0.feedUrl) == feedKey }) {
                nextFollows[index] = answer
            } else {
                nextFollows.append(answer)
            }
        } else {
            nextFollows.removeAll { UltraFeedKey.key($0.feedUrl) == feedKey }
        }
        if nextFollows != follows { follows = nextFollows }
        if on { choose([feedKey]) }
        if let feed = feeds[feedKey], feed.following != on {
            feeds[feedKey] = UltraFeedEpisodes(following: on, episodes: feed.episodes, feed: feed.feed, showcase: feed.showcase)
        }
    }

    /// A call that ends without an answer still owns its busy marker, and only its own (see `releaseAttempt`).
    private func releaseFollowBusy(_ feedKey: String, startedIn started: Int) {
        guard followMarkerEpoch[feedKey] == started, followBusy.contains(feedKey) else { return }
        followBusy.remove(feedKey)
        followMarkerEpoch[feedKey] = nil
    }

    // MARK: - Showcase podcasts
    //
    // The store's second rule beside `isEnabled`: the active profile has a YourPods client and the feed's key is in this session's
    // `GET /ultra/showcase` answer. It never reads the local Pro state. It opens only the reads, into a cache of their own with an
    // epoch, an in-flight registry and a call context of their own, so neither `disable()` (which runs on every session answer
    // without Ultra) nor a refusal can touch Ultra or Pro state. Only an account change drops it.

    /// This session's showcase list: only entries with a feed key, one per key, the first entry winning.
    ///
    /// A change to its key set tells `onFilesChanged` (once per change, never per tick). No held row moves when the list lands, so
    /// without it an account without Ultra that relaunches with a showcase episode as the loaded item, whose chapters were resolved
    /// before the list arrived, would keep the publisher's chapters until the next item load. The same hook covers a feed leaving the
    /// list and the list being emptied. A retitled entry has the same key and tells nothing. No awaits and no store calls here: the
    /// observer runs inside the write.
    private(set) var showcaseFeeds: [UltraShowcaseFeed] = [] {
        didSet {
            // One parse per listed entry, here, when the list is written: the first entry for a key names its title, trimmed, and the
            // first entry with a title is the free example the Ultra offer links to.
            var titles: [String: String] = [:]
            var example: UltraShowcaseFeed?
            for feed in showcaseFeeds {
                guard let key = UltraFeedKey.key(feed.feedUrl), titles[key] == nil else { continue }
                let title = feed.title.trimmingCharacters(in: .whitespacesAndNewlines)
                titles[key] = title
                if example == nil, !title.isEmpty { example = UltraShowcaseFeed(feedUrl: feed.feedUrl, title: title) }
            }
            let keys = Set(titles.keys)
            let changed = keys != showcaseFeedKeys
            showcaseFeedKeys = keys
            showcaseTitles = titles
            showcaseExampleFeed = example
            if changed { onFilesChanged?() }
        }
    }
    /// The feed keys of `showcaseFeeds`, kept beside it by its `didSet` so `isShowcase(feedKey:)`, which row readers call once per row,
    /// does not parse every listed URL on each call. Observed like the list, so a view that asks redraws when the list changes.
    private(set) var showcaseFeedKeys: Set<String> = []
    /// The listed title of each feed key (trimmed, `""` when the list names none), built with the key set so `showcaseTitle(feedKey:)` is
    /// a lookup. Rewritten on every list write, so a retitle redraws a view that asks.
    private(set) var showcaseTitles: [String: String] = [:]
    /// The first listed podcast with a title (trimmed), chosen when the list is written, so `showcaseExample` costs a read per pass.
    private(set) var showcaseExampleFeed: UltraShowcaseFeed?
    /// The podcast reads made on the showcase path, by feed key.
    private(set) var showcaseFeedReads: [String: UltraFeedEpisodes] = [:]
    /// The episode rows made on the showcase path, held with ratings closed. Tells `onFilesChanged` as `episodes` does.
    private(set) var showcaseEpisodes: [UltraEpisodeKey: UltraEpisodeState] = [:] {
        didSet {
            guard let hook = onFilesChanged else { return }
            if Self.fileSignature(oldValue) != Self.fileSignature(showcaseEpisodes) { hook() }
        }
    }
    private(set) var showcaseAliases: [UltraEpisodeKey: UltraEpisodeKey] = [:]
    /// Bumped only when the account changes. Every showcase call carries the one it began in, and its writes and its `handle` are
    /// dropped when it differs.
    private(set) var showcaseEpoch: Int = 0
    /// Bumped by every session answer and every account change: each is a new moment to ask the list.
    @ObservationIgnored private var showcaseGeneration = 0
    /// The generation the list was last asked in; nil before the first ask.
    @ObservationIgnored private var showcaseListGeneration: Int?
    /// The one in-flight showcase read per key. `disable()` never touches it; an account change cancels and empties it.
    @ObservationIgnored private var showcaseReadTasks: ReadRegistry = [:]

    /// Asks `GET /ultra/showcase` once per session answer for the active account, and only when the profile has a YourPods client.
    /// The answer replaces the list and drops the reads held for feeds it no longer names; any failure means no showcase this session.
    func refreshShowcase() async {
        guard let api = resolveAPI() else {
            Self.logger.debug("⟦ULTRA⟧ showcase list skipped: not a YourPods account")
            return
        }
        guard let account, advisory.account == account else {
            Self.logger.debug("⟦ULTRA⟧ showcase list skipped: no session answer for this account")
            return
        }
        guard showcaseListGeneration != showcaseGeneration else {
            Self.logger.debug("⟦ULTRA⟧ showcase list skipped: already asked this session")
            return
        }
        showcaseListGeneration = showcaseGeneration
        // Two session answers for one account can start two reads in one showcase epoch. Each remembers the generation it asked in,
        // and only the read asked last may write: an older read's late answer or failure is stale whatever it says.
        let asked = showcaseGeneration
        let started = showcaseEpoch
        do {
            let answer = try await api.showcase()
            guard showcaseEpoch == started, !Task.isCancelled else {
                Self.logger.debug("⟦ULTRA⟧ showcase list answer dropped: the account changed or the call was cancelled")
                return
            }
            guard showcaseListGeneration == asked else {
                Self.logger.debug("⟦ULTRA⟧ showcase list answer dropped: a newer read was asked since")
                return
            }
            var keys: Set<String> = []
            let listed = answer.filter { feed in UltraFeedKey.key(feed.feedUrl).map { keys.insert($0).inserted } ?? false }
            if showcaseFeeds != listed { showcaseFeeds = listed }
            dropShowcaseReads { !keys.contains($0) }
            Self.logger.notice("⟦ULTRA⟧ showcase list read feeds=\(listed.count, privacy: .public)")
        } catch {
            guard showcaseListGeneration == asked else {
                Self.logger.debug("⟦ULTRA⟧ showcase list failure dropped: a newer read was asked since")
                return
            }
            handle(error, startedIn: started, context: .showcase(feedKey: nil))
        }
    }

    /// True when the profile has a YourPods client and `feedKey` is in this session's list. Reads the observed key set, so a view that
    /// asks redraws when the list lands.
    func isShowcase(feedKey: String) -> Bool {
        guard resolveAPI() != nil else { return false }
        return showcaseFeedKeys.contains(feedKey)
    }

    /// The same, for any spelling of a feed URL.
    func isShowcase(feedUrl: String) -> Bool {
        UltraFeedKey.key(feedUrl).map { isShowcase(feedKey: $0) } ?? false
    }

    /// Whether the read surfaces show this episode's results: Ultra is on, or its podcast is a showcase feed.
    func showsResults(for subject: UltraSubject) -> Bool {
        isEnabled || isShowcase(feedKey: subject.feedKey)
    }

    /// The cheap pre-check for readers that run for every row or every render: false means no subject can show results, so none need be
    /// built. One flag test and one empty-list test, with no feed key parsed.
    var mayShowResults: Bool {
        isEnabled || !showcaseFeeds.isEmpty
    }

    /// Whether a showcase episode is ready, for the free example card: nil until the podcast's states or the episode's own read has
    /// answered (so the card says nothing about readiness yet), then whether the held row is ready. A podcast read that does not name
    /// the episode answers `false`: it is not ready. Reads the observed caches, so a view that asks redraws when an answer lands. The
    /// sheet asks on every pass, so this looks the podcast up by the subject's own feed key and parses no URL.
    func showcaseEpisodeIsReady(_ subject: UltraSubject) -> Bool? {
        let held = episode(for: subject)
        guard feed(forFeedKey: subject.feedKey) != nil || held != nil else { return nil }
        return held?.state == .ready
    }

    /// Whether unlocking this episode is free: an account with Ultra, and a podcast the server calls a showcase podcast, by this
    /// session's list or by its own read's `showcase` flag. The unlock card draws only for such an account, so an account without
    /// Ultra never asks.
    func unlockIsFree(for subject: UltraSubject) -> Bool {
        isEnabled && (isShowcase(feedKey: subject.feedKey) || feed(forFeedKey: subject.feedKey)?.showcase == true)
    }

    /// The Enhanced share item for this episode, or nil when a share menu must not offer it
    /// (`EnhancedShareOffer.resolve`). Reads Ultra's own cache only: a showcase cache row is not this account's unlock. `feedLogin`
    /// is whether a login is stored for the subject's feed, read off the main actor by the caller; nil (not read yet) offers nothing.
    func enhancedShareOffer(for subject: UltraSubject, feedLogin: FeedCredentialPresence?) -> EnhancedShareOffer? {
        let showcase = isShowcase(feedKey: subject.feedKey) || feed(forFeedKey: subject.feedKey)?.showcase == true
        return EnhancedShareOffer.resolve(isUltra: isEnabled, ownEpisodeState: Self.held(subject, in: episodes, aliases: aliases)?.state,
                                          isShowcase: showcase, enhancedShares: credits?.enhancedShares,
                                          podcastUrl: subject.podcastUrl, episodeUrl: subject.audioUrl, episodeGuid: subject.guid,
                                          feedLogin: feedLogin)
    }

    /// Adopts the share answer's `enhancedLeft` into the held count, so the item's subtitle is right before the next credits read.
    /// The answer is the authority: the count only moves to what the server said.
    func noteEnhancedSharesLeft(_ left: Int) {
        guard var held = credits, let shares = held.enhancedShares else {
            Self.logger.debug("⟦ULTRA⟧ enhanced shares left not adopted: no count held")
            return
        }
        let used = shares.limit - min(max(0, left), shares.limit)
        guard used != shares.used else { return }
        held.enhancedShares = UltraEnhancedShares(limit: shares.limit, used: used, resetsAt: shares.resetsAt)
        credits = held
    }

    /// The free example the Ultra offer links to: the first listed podcast with a title (trimmed, so a caller draws `title` as it is), nil
    /// with no YourPods client or when no listed podcast has one. The offer asks on every pass, so the choice is made when the list is
    /// written and this reads it. Observed, so an offer that asks redraws when the list lands. The offer's button opens `feedUrl` through
    /// `NavigationState.openPodcastPage` and is labelled `UltraShowcaseCopy.seeExample(title:)`; it is not built yet.
    var showcaseExample: UltraShowcaseFeed? {
        guard resolveAPI() != nil else { return nil }
        return showcaseExampleFeed
    }

    /// The listed title of the showcase feed, trimmed; `""` when the list names none. A lookup in the map built when the list was written.
    func showcaseTitle(feedKey: String) -> String {
        showcaseTitles[feedKey] ?? ""
    }

    /// One showcase podcast's read, into the showcase cache. `fresh: false` returns what is held.
    private func loadShowcaseFeed(api: any UltraAPI, feedUrl: String, feedKey: String, fresh: Bool) async {
        if !fresh, showcaseFeedReads[feedKey] != nil { return }
        let started = showcaseEpoch
        let wireUrl = UltraFeedKey.wireValue(feedUrl)
        await once("feed\n\(started)\n\(feedKey)", in: \.showcaseReadTasks) { [self] in
            await readShowcaseFeed(api: api, wireUrl: wireUrl, feedKey: feedKey, started: started)
        }
    }

    private func readShowcaseFeed(api: any UltraAPI, wireUrl: String, feedKey: String, started: Int) async {
        do {
            let answer = try await api.feedEpisodes(feedUrl: wireUrl)
            guard showcaseEpoch == started, !Task.isCancelled else {
                Self.logger.debug("⟦ULTRA⟧ showcase podcast answer dropped: the account changed or the call was cancelled")
                return
            }
            // A feed the list dropped while the read was out (a refusal, a new answer, no YourPods client) must not come back.
            guard isShowcase(feedKey: feedKey) else {
                Self.logger.debug("⟦ULTRA⟧ showcase podcast answer dropped: the feed is no longer listed")
                return
            }
            let closed = answer.episodes.map(Self.closingRatings)
            var nextEpisodes = showcaseEpisodes
            for row in closed { Self.put(row, feedKey: feedKey, into: &nextEpisodes) }
            if nextEpisodes != showcaseEpisodes { showcaseEpisodes = nextEpisodes }
            let held = UltraFeedEpisodes(following: answer.following, episodes: closed, feed: answer.feed, showcase: answer.showcase)
            if showcaseFeedReads[feedKey] != held { showcaseFeedReads[feedKey] = held }
            Self.logger.debug("⟦ULTRA⟧ showcase feed read rows=\(closed.count, privacy: .public)")
        } catch {
            handle(error, startedIn: started, context: .showcase(feedKey: feedKey))
        }
    }

    /// One showcase episode's single read, into the showcase cache. Nothing is sent when its results are held, unless `fresh`.
    private func loadShowcaseEpisode(api: any UltraAPI, subject: UltraSubject, fresh: Bool) async {
        if !fresh, let held = Self.held(subject, in: showcaseEpisodes, aliases: showcaseAliases), Self.hasResults(held) { return }
        guard let first = subject.keys.first else { return }
        let started = showcaseEpoch
        await once("episode\n\(started)\n\(first.raw)", in: \.showcaseReadTasks) { [self] in
            await readShowcaseEpisode(api: api, subject: subject, started: started)
        }
    }

    /// Holds the answer under the server's keys and aliases the asking row's other keys to it. Unlike `readEpisode` it merges no
    /// votes, sets no poll pace and drops no failure: a showcase read is read-only, and a nil answer (`404 not_unlocked`) holds nothing.
    private func readShowcaseEpisode(api: any UltraAPI, subject: UltraSubject, started: Int) async {
        do {
            let reply = try await api.episode(feedUrl: subject.wireFeedUrl, guid: subject.guid, enclosureUrl: subject.audioUrl)
            guard showcaseEpoch == started, !Task.isCancelled else {
                Self.logger.debug("⟦ULTRA⟧ showcase episode answer dropped: the account changed or the call was cancelled")
                return
            }
            guard isShowcase(feedKey: subject.feedKey) else {
                Self.logger.debug("⟦ULTRA⟧ showcase episode answer dropped: the feed is no longer listed")
                return
            }
            guard let answer = reply else {
                Self.logger.debug("⟦ULTRA⟧ showcase episode read state=not_unlocked")
                return
            }
            let row = Self.closingRatings(answer.state)
            var nextEpisodes = showcaseEpisodes
            var nextAliases = showcaseAliases
            Self.put(row, feedKey: subject.feedKey, into: &nextEpisodes)
            Self.alias(subject, answer: row, into: &nextAliases)
            // The aliases first, as in `adopt`: the rows' write fires `onFilesChanged`, whose reader may reach the row only by an alias.
            if nextAliases != showcaseAliases { showcaseAliases = nextAliases }
            if nextEpisodes != showcaseEpisodes { showcaseEpisodes = nextEpisodes }
            Self.logger.debug("⟦ULTRA⟧ showcase episode read state=\(row.state.raw, privacy: .public)")
        } catch {
            handle(error, startedIn: started, context: .showcase(feedKey: subject.feedKey))
        }
    }

    /// `row` as a showcase row is held: ratings closed and no votes, as `ratingsDidClose()` leaves a row. The results view builds its
    /// thumbs target from the held row, so a showcase podcast draws no thumbs (read-only in this build).
    private static func closingRatings(_ row: UltraEpisodeState) -> UltraEpisodeState {
        var closed = row
        closed.ratingsOpen = false
        closed.feedback = nil
        return closed
    }

    /// Drops the list entries, podcast reads, rows and aliases of every feed key `isDropped` accepts.
    private func dropShowcaseReads(where isDropped: (String) -> Bool) {
        let listed = showcaseFeeds.filter { UltraFeedKey.key($0.feedUrl).map { !isDropped($0) } ?? false }
        if showcaseFeeds != listed { showcaseFeeds = listed }
        let reads = showcaseFeedReads.filter { !isDropped($0.key) }
        if showcaseFeedReads != reads { showcaseFeedReads = reads }
        let aliases = showcaseAliases.filter { !isDropped(Self.feedKey(of: $0.key)) && !isDropped(Self.feedKey(of: $0.value)) }
        if showcaseAliases != aliases { showcaseAliases = aliases }
        let rows = showcaseEpisodes.filter { !isDropped(Self.feedKey(of: $0.key)) }
        if showcaseEpisodes != rows { showcaseEpisodes = rows }
    }

    /// The feed key an episode key is filed under: the part before its first newline (`UltraEpisodeKey`'s format).
    private static func feedKey(of key: UltraEpisodeKey) -> String {
        String(key.raw.prefix { $0 != "\n" })
    }

    /// No showcase this session: the list and everything read under it go. The in-flight reads may land; nothing is listed for them.
    private func emptyShowcase() {
        if !showcaseFeeds.isEmpty { showcaseFeeds = [] }
        if !showcaseFeedReads.isEmpty { showcaseFeedReads = [:] }
        if !showcaseAliases.isEmpty { showcaseAliases = [:] }
        if !showcaseEpisodes.isEmpty { showcaseEpisodes = [:] }
    }

    /// The account changed: a new showcase epoch drops every call still out, the in-flight reads are cancelled, the list and its
    /// cache go, and the next session answer asks the list again. It logs only when an account was actually replaced: the launch
    /// seed (the first account a nil-account store learns) clears an empty state and says nothing.
    private func clearShowcase(replacedAnAccount: Bool) {
        showcaseEpoch += 1
        showcaseGeneration += 1
        for read in showcaseReadTasks.values { read.task.cancel() }
        if !showcaseReadTasks.isEmpty { showcaseReadTasks = [:] }
        emptyShowcase()
        if replacedAnAccount { Self.logger.notice("⟦ULTRA⟧ showcase cleared: account changed") }
    }

    // MARK: - One-off source picks and the source inputs

    /// One-off picks, per kind and episode key, until relaunch. Memory only, never synced; `disable()` keeps them.
    private(set) var sourceChoices: [UltraSourceChoiceKey: UltraSource] = [:]

    /// The one-off pick for this episode and kind, found by the subject's guid key first and then its audio key.
    func sourceChoice(kind: UltraSourceKind, subject: UltraSubject) -> UltraSource? {
        for key in subject.keys {
            if let pick = sourceChoices[UltraSourceChoiceKey(kind: kind, key: key)] { return pick }
        }
        return nil
    }

    /// Holds a one-off pick under every key of the subject, so the next lookup finds it by guid or by audio address. It writes
    /// no setting and reaches no server, and it works for every account, Ultra or not.
    func chooseSource(kind: UltraSourceKind, subject: UltraSubject, source: UltraSource) {
        var next = sourceChoices
        for key in subject.keys { next[UltraSourceChoiceKey(kind: kind, key: key)] = source }
        if next != sourceChoices { sourceChoices = next }
    }

    /// The raw synced values for `kind`, for every account: the library podcast's override and the global key.
    func sourceSettings(kind: UltraSourceKind, feedUrl: String) -> (podcastOverride: String?, global: String?) {
        let override = podcastSettings(feedUrl)
        switch kind {
        case .transcript: return (override?.ultraTranscriptSource, settingsManager.ultraTranscriptSourceRaw)
        case .chapters: return (override?.ultraChaptersSource, settingsManager.ultraChaptersSourceRaw)
        }
    }

    // MARK: - Ultra-only lookups
    //
    // In Ultra-only mode the listener's library lives on their own server or on the device, and our server may learn of a podcast or
    // an episode only when the listener chooses to use Ultra on it. So the two passive reads, `GET /ultra/episodes?feedUrl=` and
    // `GET /ultra/episode`, go out in the mode only for what the listener chose. With the mode absent every
    // read goes out exactly as before: the gate's first test is `servesUltraOnly`.

    /// The feed keys this account has chosen to use Ultra on: its follows, the feeds of its requests, the podcasts it tapped an Ultra
    /// action on (unlock, automatic on), the feeds its ratings are about, and, in the mode, what this device stored for the account
    /// (`chosenFeedsKey`). A finished moment or topic, or a new rating, needs a held result, which exists only for a podcast already
    /// here or a showcase one, so neither adds anything. Never a podcast the store only read: that is what keeps a read made under an
    /// ordinary account from letting a lookup through in the mode. Stored and observed, so a view's question is one set lookup; written
    /// only when it grows; emptied by `disable()`.
    private(set) var chosenFeedKeys: Set<String> = []
    /// Whether the store serves an Ultra-only account, as `servesUltraOnly` answered when `reevaluate()` last turned the store on or kept
    /// it on (every change of the mode or the account reaches `reevaluate()`). For views, which must not ask the resolver on every pass
    /// (it reads the saved profiles); the gate itself asks `servesUltraOnly` live.
    private(set) var ultraOnlyMode: Bool = false

    /// The views' question, for their task keys and the unlock card: may this podcast's states be read now? Always yes with the mode
    /// absent. In the mode, yes for a chosen or showcase podcast; otherwise no, which until both lists land means "not known yet": a
    /// view keys its read on this answer, so the read runs once it turns yes. Reads stored, observed state only.
    func mayLookUpFeed(feedKey: String) -> Bool {
        !ultraOnlyMode || chosenFeedKeys.contains(feedKey) || showcaseFeedKeys.contains(feedKey)
    }

    /// The same, for any spelling of a feed URL. With the mode absent no URL is parsed; an address with no feed key is never yes.
    func mayLookUpFeed(feedUrl: String) -> Bool {
        guard ultraOnlyMode else { return true }
        return UltraFeedKey.key(feedUrl).map { mayLookUpFeed(feedKey: $0) } ?? false
    }

    /// What the episode sheet tells the unlock card about the subject's podcast. `inLibrary` is the
    /// sheet's own library check. Reads stored, observed state only: the sheet asks on every pass.
    func cardFeed(for subject: UltraSubject, inLibrary: Bool) -> UltraFeedInfo? {
        // A browsed podcast, a held read, or the mode absent: only those decide, so an ordinary account's sheet observes nothing new.
        guard inLibrary else { return Self.cardFeed(inLibrary: false, read: nil, ultraOnly: false, mayLookUp: true, listsLoaded: false, tapped: false) }
        let read = feed(forFeedKey: subject.feedKey)
        guard ultraOnlyMode, read == nil else {
            return Self.cardFeed(inLibrary: true, read: read, ultraOnly: false, mayLookUp: true, listsLoaded: false, tapped: false)
        }
        return Self.cardFeed(inLibrary: true, read: nil, ultraOnly: true, mayLookUp: mayLookUpFeed(feedKey: subject.feedKey),
                             listsLoaded: requestsLoaded && followsLoaded, tapped: attempt(for: subject) != nil)
    }

    /// The card's podcast value, as a pure function. A podcast outside the library gets a locally built "supported" value, so nothing
    /// is sent for it before the tap. A library podcast gets the store's read once it is held (nil until then keeps the card hidden).
    /// In Ultra-only mode, with no read held, a library podcast is treated as one outside the library when its read is withheld and
    /// both lists have landed (before that the card waits, so it never flashes Unlock for an episode a list is about to say is
    /// unlocked), and when the listener has tapped Unlock on the episode, so the card does not vanish while the read the tap allowed is
    /// on its way. With the mode absent a library podcast gets the read alone, as before.
    static func cardFeed(inLibrary: Bool, read: UltraFeedEpisodes?, ultraOnly: Bool, mayLookUp: Bool, listsLoaded: Bool,
                         tapped: Bool) -> UltraFeedInfo? {
        let local = UltraFeedInfo(supported: true, reason: nil)
        guard inLibrary else { return local }
        if let read { return read.feed }
        guard ultraOnly, tapped || (listsLoaded && !mayLookUp) else { return nil }
        return local
    }

    /// The feed gate (rules 2 to 4): the mode is absent, the podcast is a showcase podcast, or the listener chose it. A "no" while the
    /// lists have not landed is "not known yet", and the read waits for a view to ask again; it is never sent just in case.
    private func mayAskAboutFeed(_ feedKey: String, showcase: Bool) -> Bool {
        chosenFeedKeys.contains(feedKey) || showcase || !servesUltraOnly
    }

    /// The part of `chosenFeedKeys` the server also holds (requests, follows, answered taps, ratings) and this device stores in the
    /// mode. A refused tap wrote nothing on the server, so it stays in memory only. Emptied by `disable()`.
    @ObservationIgnored private var confirmedFeedKeys: Set<String> = []
    /// What `defaults` holds for the account under `chosenFeedsKey`, as last read or written; nil until read.
    @ObservationIgnored private var storedChosenFeedKeys: Set<String>?

    /// The key the stored set lives under: one per account, like `ultraSeen_<account>`. Device-only, never sent anywhere; it holds feed
    /// keys as `UltraFeedKey` computes them, so an unlock that fell off the server's 200-row requests list is still found here.
    static func chosenFeedsKey(account: String) -> String { "ultraChosenFeeds_\(account)" }

    /// Adds `keys` to `chosenFeedKeys`, writing it only when it grows. A `confirmed` choice is one the server holds too: in the mode it
    /// is stored for the account, written only when the stored set grows.
    private func choose(_ keys: Set<String>, confirmed: Bool = true) {
        if !keys.isSubset(of: chosenFeedKeys) { chosenFeedKeys.formUnion(keys) }
        guard confirmed, !keys.isSubset(of: confirmedFeedKeys) else { return }
        confirmedFeedKeys.formUnion(keys)
        storeChosenFeeds()
    }

    /// Reads the account's stored set into `chosenFeedKeys`, with the feeds of its ratings. In the mode only, where `reevaluate()` turns
    /// the store on: a value that is not a list of strings reads as none.
    private func loadChosenFeeds() {
        guard ultraOnlyMode, let account else { return }
        let stored = Set(defaults.stringArray(forKey: Self.chosenFeedsKey(account: account)) ?? [])
        storedChosenFeedKeys = stored
        choose(stored.union(ratedFeedKeys()))
    }

    /// Writes `confirmedFeedKeys`, joined with what is stored, when that is more than is stored. In the mode only, so an ordinary
    /// account's device state is as it was.
    private func storeChosenFeeds() {
        guard ultraOnlyMode, let account else { return }
        let key = Self.chosenFeedsKey(account: account)
        let stored = storedChosenFeedKeys ?? Set(defaults.stringArray(forKey: key) ?? [])
        let next = stored.union(confirmedFeedKeys)
        storedChosenFeedKeys = stored
        guard next != stored else { return }
        defaults.set(next.sorted(), forKey: key)
        storedChosenFeedKeys = next
        Self.logger.debug("⟦ULTRA⟧ chosen feeds stored count=\(next.count, privacy: .public)")
    }

    /// The feed keys of a list of feed URLs; an address with no feed key is left out.
    private static func feedKeys(_ urls: [String]) -> Set<String> {
        Set(urls.compactMap { UltraFeedKey.key($0) })
    }

    /// The mode as `servesUltraOnly` answers it now, taken where `reevaluate()` turns the store on or keeps it on. When it differs from
    /// the one the store last served, nothing read under the other may carry over: the store empties itself first. A
    /// same-account mode change reaches the store as `reevaluate()` alone, so `disable()` would not otherwise run.
    private func adoptMode() {
        let mode = servesUltraOnly
        guard mode != ultraOnlyMode else { return }
        disable()
        ultraOnlyMode = mode
        Self.logger.notice("⟦ULTRA⟧ Ultra-only mode \(mode ? "on" : "off", privacy: .public): what was read before is dropped")
    }

    /// The episode gate, a backstop behind the callers, which already ask only about a ready episode: the mode is absent, the
    /// podcast is a showcase podcast, or the episode is the listener's. That is: in the requests list; held in a state the server defines as
    /// this account's own (`ready`, `processing`, `failed`), never a row another listener's processing put there (`available`) or
    /// nobody's (`unavailable`); tapped (an unlock attempt); or the target of a rating. Called from tasks only, never a view body.
    private func mayAskAboutEpisode(_ subject: UltraSubject) -> Bool {
        if !servesUltraOnly || isShowcase(feedKey: subject.feedKey) { return true }
        if subject.keys.contains(where: { requestIndex[$0] != nil }) { return true }
        if let held = Self.held(subject, in: episodes, aliases: aliases), [.ready, .processing, .failed].contains(held.state) { return true }
        if let first = subject.keys.first, attempts[first] != nil { return true }
        return voteBook?.entries.contains { Self.names(subject, $0.target) } == true
    }

    /// Whether a rating's target is this subject's episode: the same podcast, and the same guid or (for a target without one) audio.
    private static func names(_ subject: UltraSubject, _ target: UltraVoteTarget) -> Bool {
        guard UltraFeedKey.key(target.feedUrl) == subject.feedKey else { return false }
        if let guid = target.guid { return guid == subject.guid }
        return target.enclosureUrl == subject.audioUrl
    }

    /// The feeds of the ratings this device holds for the account: a rating is a choice to use Ultra on its episode.
    private func ratedFeedKeys() -> Set<String> {
        Self.feedKeys(voteBook?.entries.map(\.target.feedUrl) ?? [])
    }

    // MARK: - Ratings

    /// The listener's ratings (set once at launch by the app). A read that answers `ratingsOpen` merges its served votes into it.
    @ObservationIgnored var voteBook: UltraVoteBook?

    /// Merges the served votes of a ready answer into the book. Nothing is merged unless the book exists and was set when the read
    /// started, the answer is ready, it says `ratingsOpen` (an answer without it says nothing about votes) and it names a generation.
    /// `mark` is the book's `writeMark` when the read started.
    private func mergeServedVotes(_ state: UltraEpisodeState, subject: UltraSubject, readStartedAt mark: UInt64?) {
        guard let book = voteBook, let mark, state.state == .ready, state.ratingsOpen, let generation = state.generation else {
            Self.logger.debug("⟦ULTRA⟧ vote read not merged: no book, or the answer is not a ready one that says ratings are open")
            return
        }
        book.merge(state.feedback ?? [], subject: subject, generation: generation, readStartedAt: mark)
    }

    /// Reads the episode again whatever is held and joins no read that started earlier: after a ready unlock answer, which carries no results.
    /// Its own `once` key keeps it from joining an earlier `loadEpisode` read, which may carry an older generation.
    func rereadEpisode(_ subject: UltraSubject) async {
        guard isEnabled, let api = resolveAPI() else {
            Self.logger.debug("⟦ULTRA⟧ vote re-read skipped: store not enabled")
            return
        }
        guard mayAskAboutEpisode(subject) else {
            Self.logger.debug("⟦ULTRA⟧ re-read withheld: Ultra-only, and the listener has not used Ultra on this episode")
            return
        }
        guard let first = subject.keys.first else { return }
        let started = epoch
        await once("reread\n\(started)\n\(first.raw)") { [self] in
            await readEpisode(api: api, subject: subject, started: started)
        }
    }

    /// The same, for the episode a stale vote was about. Addressed by audio when the target has no guid, else by the held row's.
    func rereadEpisode(for target: UltraVoteTarget) async {
        guard let feedKey = UltraFeedKey.key(target.feedUrl) else {
            Self.logger.debug("⟦ULTRA⟧ vote re-read skipped: the vote's feed has no key")
            return
        }
        let audio = target.enclosureUrl ?? target.guid.flatMap { episodes[.guid(feedKey: feedKey, guid: $0)]?.enclosureUrl }
        guard let subject = UltraSubject(podcastUrl: target.feedUrl, guid: target.guid, audioUrl: audio) else {
            Self.logger.debug("⟦ULTRA⟧ vote re-read skipped: the episode is not held")
            return
        }
        await rereadEpisode(subject)
    }

    /// `403 ratings_closed`: every held row reads as closed until a read says `ratingsOpen` again.
    func ratingsDidClose() {
        var next = episodes
        for (key, row) in episodes where row.ratingsOpen {
            var closed = row
            closed.ratingsOpen = false
            next[key] = closed
        }
        guard next != episodes else { return }
        episodes = next
        Self.logger.notice("⟦ULTRA⟧ vote ratings closed: thumbs hidden until a read opens them")
    }

    /// The target a thumbs row on this subject's `kind` rates; nil unless Ultra is on and the held answer can be rated.
    func ratingTarget(for subject: UltraSubject?, kind: UltraRatingKind) -> UltraVoteTarget? {
        guard isEnabled, let subject else { return nil }
        return UltraVoteTarget.forRating(subject: subject, result: episode(for: subject), kind: kind)
    }

    /// The same for the item the player holds; a clip row's is its episode's. Built after the flag, as the chapter source builds its
    /// subject, and it reads only observed state (`isEnabled`, `episodes`, `aliases`), because the chapter coordinator tracks it.
    func ratingTarget(forItem item: QueueItem?, kind: UltraRatingKind) -> UltraVoteTarget? {
        guard isEnabled, let item, let subject = UltraSubject(queueItem: item.episodeOfClip ?? item) else { return nil }
        return UltraVoteTarget.forRating(subject: subject, result: episode(for: subject), kind: kind)
    }

    /// Whether the session says ratings are open (`/auth/session` `ultraRatingsOpen`). ADVISORY, for the one surface tied to no episode: the
    /// data-transparency ratings row. The thumbs rows never read it: they draw from the held episode answer's `ratingsOpen`.
    var ratingsOpenAdvisory: Bool { subscriptionManager.ultraRatingsOpen }
}
