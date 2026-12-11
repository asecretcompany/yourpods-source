import Foundation
import os

/// The app's one owner of the Ultra offer. It loads the server's `GET /account/ultra` answer,
/// buys the Ultra product, and waits for `/auth/session` to confirm the purchase. `YourPodsApp` creates one and passes it by
/// `.environment(...)`, so the confirming state and the wait outlive a closed sheet.
///
/// What an account sees is `UltraOfferPolicy.resolve`; the model only gathers the policy's inputs and has no rule of its own.
/// What it remembers is kept per account for the whole launch, through every account switch, and only the active account's is
/// ever shown (confirming lasts for the rest of the launch or until the session says Ultra). It never turns Ultra on:
/// session answers go to `applySession`, and only the server's answer there decides. RevenueCat's `ultra` entitlement only shows
/// "being confirmed" in place of Buy and prompts a one-off session check, at most once a minute; no check is ever repeated on a timer.
@MainActor @Observable
final class UltraOfferModel {
    /// What the model reads and calls. Closures, so tests need no singletons.
    struct Dependencies {
        /// The `GET /account/ultra` client of the Ultra account (the active YourPods profile's, or the saved one used for Ultra only);
        /// nil when there is none.
        var offerAPI: @MainActor () -> (any UltraAccountAPI)?
        /// The `/auth/session` client of the Ultra account; nil when there is none.
        var sessionAPI: @MainActor () -> (any YourPodsAccountAPI)?
        /// The Ultra account; nil when there is none (the active profile is not a YourPods account and the Ultra-only mode is absent).
        /// A different value is a different account.
        var activeAccountID: @MainActor () -> String?
        /// Whether the last session answer said Ultra.
        var sessionSaysUltra: @MainActor () -> Bool
        /// Whether RevenueCat's current snapshot for the signed-in account has the `ultra` entitlement: the listener has paid and the
        /// server may not have heard yet. It shows "being confirmed" in place of Buy and prompts a session check; it never turns Ultra on.
        var rcHasUltraEntitlement: @MainActor () -> Bool
        var channel: @MainActor () -> BuildChannel
        /// The App Store storefront's country code. Read once per fetch of the offer.
        var storefrontCountryCode: @MainActor () async -> String?
        /// The Ultra product's localized price; nil until it has loaded.
        var ultraDisplayPrice: @MainActor () -> String?
        /// The yearly product's localized price and its saving against twelve months; nil unless both Ultra products have loaded.
        var ultraYearlyPrice: @MainActor () -> UltraYearlyPrice?
        /// Fetches RevenueCat's `ultra` offering once more if it is missing: at most once per launch per account, which the callee keeps.
        var retryOfferingIfMissing: @MainActor () async -> Void
        /// Buys the given Ultra plan.
        var purchase: @MainActor (UltraPlan) async -> UltraPurchaseOutcome
        /// `.purchased` here only means the restore call completed.
        var restore: @MainActor () async -> UltraPurchaseOutcome
        /// Records a completed purchase, the way a Pro purchase is recorded. Called once per purchase, and only while the buying
        /// account (its id is passed) is still the active one.
        var recordPurchase: @MainActor (String) -> Void
        /// Applies a `/auth/session` answer, as every session check does.
        var applySession: @MainActor (ProSessionResponse) -> Void
        var sleep: @Sendable (Duration) async throws -> Void
        var now: @MainActor () -> Date
        var isMac: Bool
    }

    /// The confirmation wait's delays. They are successive, so the checks fall at about 0, 2, 7, 17 and 47 seconds.
    static let confirmDelays: [Duration] = [.seconds(2), .seconds(5), .seconds(10), .seconds(30)]
    /// The fewest seconds between two fetches of the offer for one account: `/account` routes share a limit of 10 requests a
    /// minute per IP address. Only a purchase being confirmed skips it, once.
    static let minimumRefetchInterval: TimeInterval = 60
    /// The fewest seconds between two session checks for one account that is only "paid, awaiting the server" (RevenueCat says paid,
    /// the session does not say Ultra, no purchase in this launch, no check owed after a failed purchase). The server may never grant
    /// it, so without this every Settings appearance and every return to the foreground would ask again.
    static let minimumAwaitingServerCheckInterval: TimeInterval = 60

    /// A line to show under the offer's buttons.
    enum Message: Equatable { case otherAccount, purchaseFailed, nothingToRestore, restoreFailed }

    /// What the model remembers about one account, for the rest of the launch.
    private struct AccountMemory {
        /// The last good server answer. A failed fetch keeps it.
        var offer: AccountUltraOffer?
        var storefrontIsUS = false
        /// When the offer was last asked for, answered or not. A cancelled ask, or an answer dropped because another account had
        /// become active, does not count; nil after a purchase is confirmed, so the reload is never skipped.
        var lastFetch: Date?
        /// Counts this account's fetches, so a fetch gives back its minute only if no later fetch has taken it since.
        var fetchGeneration = 0
        /// `.confirming(...)` from a purchase until the session says Ultra.
        var confirming: UltraOfferState?
        var message: Message?
        /// A purchase failed, perhaps after the charge: one session check is owed on the next Settings appearance or return to the
        /// foreground. Cleared when that check is sent.
        var owesSessionCheck = false
        /// When `checkOwedSession` last sent a check for this account, by the model's clock: a check owed only because the account is
        /// "paid, awaiting the server" waits `minimumAwaitingServerCheckInterval` after it.
        var lastOwedCheck: Date?
        /// The id of the confirmation wait running for the account, nil when none runs. Kept here, beside `waitTimedOut`, so the sheet
        /// redraws when a wait starts or ends; only the wait that set it clears it.
        var runningWait: UUID?
        /// This launch's latest confirmation wait for the account ran out without the server saying Ultra. Cleared when another wait
        /// starts, when a purchase starts, and when the session says Ultra.
        var waitTimedOut = false
        /// A session check made in this launch (a one-off check, or one of a wait's) answered "not Ultra" for the account: the server has
        /// been asked and said no. Cleared when a purchase starts (an answer from before the payment says nothing about it) and when the
        /// session says Ultra; a restore keeps it.
        var sessionSaidNotUltra = false
    }

    /// What one session check found.
    private enum SessionAnswer { case ultra, notUltra, failed, abandoned }

    /// What a session check owed at an entry point came to: none was owed (or none could be sent), one was sent and did not find Ultra,
    /// one was owed only for "paid, awaiting the server" and a check went out less than a minute ago, or the call has nothing more to do
    /// (the session said Ultra and the offer was reloaded, or another call's check is answering).
    private enum OwedCheck { case none, sent, tooSoon, handled }

    private static let logger = Logger(subsystem: "com.yourpods", category: "ultra")

    /// Each account's memory, by account id. Nothing is ever removed in a launch; only the active account's is shown.
    private var memories: [String: AccountMemory] = [:]
    /// Whether a purchase is in flight. A second `buy()` meanwhile does nothing; the view disables Subscribe.
    private(set) var isBuying = false
    /// Whether a restore is in flight. A second `restore()` meanwhile does nothing.
    private(set) var isRestoring = false
    @ObservationIgnored private let dependencies: Dependencies
    /// The running confirmation wait: its id (so a finished wait clears only itself), the account it confirms, and its task.
    @ObservationIgnored private var confirmation: (id: UUID, account: String, task: Task<Void, Never>)?
    /// The account a one-off session check is in flight for, so overlapping calls send one check.
    @ObservationIgnored private var sessionCheckInFlight: String?

    init(dependencies: Dependencies) {
        self.dependencies = dependencies
    }

    // MARK: - What the views read

    /// What the active account sees: `.nothing` without an active YourPods account or a server answer. A listener RevenueCat says has
    /// paid, while the session does not say Ultra, is confirming, whatever this launch remembers: that is what survives a relaunch inside
    /// the webhook window, and it is never Ultra itself (the policy drops confirming once the session says Ultra).
    var state: UltraOfferState {
        let account = dependencies.activeAccountID()
        let current = account.flatMap { memories[$0] }
        return UltraOfferPolicy.resolve(.init(
            hasActiveAccount: account != nil,
            offer: current?.offer,
            sessionSaysUltra: dependencies.sessionSaysUltra(),
            channel: dependencies.channel(),
            isMac: dependencies.isMac,
            storefrontIsUS: current?.storefrontIsUS ?? false,
            priceLoaded: dependencies.ultraDisplayPrice() != nil,
            purchaseInFlight: paidAwaitingServer() ? .confirming(waitingForApproval: false) : current?.confirming))
    }

    var message: Message? { dependencies.activeAccountID().flatMap { memories[$0]?.message } }

    /// The Ultra product's localized price; nil until it has loaded.
    var displayPrice: String? { dependencies.ultraDisplayPrice() }

    /// The plan Subscribe buys when the yearly plan is offered: yearly until the listener picks another. It is only a
    /// choice: `planToBuy` decides what is bought.
    private(set) var selectedPlan: UltraPlan = .yearly

    /// Whether the active account's Buy offer includes the yearly plan beside the monthly one: `UltraOfferPolicy.offersYearly` for the
    /// active account's state and server answer, with the yearly price loaded.
    var offersYearly: Bool {
        UltraOfferPolicy.offersYearly(state: state, offer: activeAccountOffer, yearlyPriceLoaded: dependencies.ultraYearlyPrice() != nil)
    }

    /// The yearly product's localized price and its saving; nil unless the yearly plan is offered.
    var yearlyPrice: UltraYearlyPrice? { offersYearly ? dependencies.ultraYearlyPrice() : nil }

    /// The plan `buy()` buys: the selected one while the yearly plan is offered, otherwise monthly, whatever was selected.
    var planToBuy: UltraPlan { offersYearly ? selectedPlan : .monthly }

    /// Picks the plan Subscribe buys while the yearly plan is offered.
    func select(_ plan: UltraPlan) {
        selectedPlan = plan
    }

    /// Whether the last session answer said Ultra, for the sheet to announce a confirmed purchase. Read-only.
    var ultraIsOn: Bool { dependencies.sessionSaysUltra() }

    /// Whether "being confirmed" is overdue for the active account, so the sheet says what to do instead. The state must be
    /// `.confirming(waitingForApproval: false)` with no confirmation wait running for the account. Then either this launch's latest wait
    /// ran out, or the state comes only from "paid, awaiting the server" (no purchase made in this launch: a relaunch, a failed purchase
    /// RevenueCat then shows as paid, a restore) and a session check made in this launch has answered "not Ultra". So a relaunch inside
    /// the webhook window first shows the ordinary "being confirmed". Never for Ask to Buy.
    var confirmingIsOverdue: Bool {
        guard let account = dependencies.activeAccountID(), state == .confirming(waitingForApproval: false) else { return false }
        let memory = memories[account]
        guard memory?.runningWait == nil else { return false }
        if memory?.waitTimedOut == true { return true }
        return memory?.confirming == nil && paidAwaitingServer() && memory?.sessionSaidNotUltra == true
    }

    /// Whether this build buys in the App Store sandbox (development or TestFlight), where a test purchase unlocks Ultra only for an
    /// account the server has enabled for testing.
    var isSandboxBuild: Bool {
        switch dependencies.channel() {
        case .development, .testFlight: true
        case .appStore, .unknown: false
        }
    }

    // MARK: - Entry points

    /// Settings appeared. On iOS, with no Ultra price loaded, first asks for RevenueCat's `ultra` offering once more (the
    /// callee keeps it to once per launch per account). Asks `/auth/session` once if a check is owed (`checkOwedSession`). Then fetches
    /// the offer, at most once every `minimumRefetchInterval` seconds per account; an answer that shows a live subscription while the
    /// session does not say Ultra asks the session once, unless this call has asked already or held back an owed check because one went
    /// out less than a minute ago. So one appearance sends at most one session check.
    /// Whether a sandbox build may sell the active account Pro, from a fresh `GET /account/ultra` (`appStoreSandboxProOk`).
    /// Asked at the Pro sheet's tap, past the once-a-minute rule, so a stale answer never decides. No active account, no
    /// client or a failed fetch is a no, even when an earlier answer said yes. The answer is remembered as any fetch is.
    func freshSandboxProAnswer() async -> Bool {
        guard let account = activeAccount() else { return false }
        guard await fetchOffer(for: account), isActive(account) else {
            Self.logger.info("⟦ULTRA⟧ sandbox Pro: no fresh answer for the active account, so no")
            return false
        }
        return memories[account]?.offer?.appStoreSandboxProOk == true
    }

    func settingsAppeared() async {
        guard let account = activeAccount() else { return }
        if dependencies.ultraDisplayPrice() == nil {
            await dependencies.retryOfferingIfMissing()
            guard isActive(account) else { return }
        }
        let owed = await checkOwedSession(account)
        if owed == .handled { return }
        guard isActive(account) else { return }
        if let last = memories[account]?.lastFetch, dependencies.now().timeIntervalSince(last) < Self.minimumRefetchInterval {
            Self.logger.debug("⟦ULTRA⟧ offer: fetched less than a minute ago; keeping the last answer")
            return
        }
        guard await fetchOffer(for: account), owed == .none else { return }
        await checkStaleSession(account)
    }

    /// Buys Ultra, one purchase at a time, and only while the active account's state is Buy. The plan is `planToBuy`, read as the
    /// purchase starts. The outcome belongs to the account that
    /// started the purchase, even if another account is active when it ends. A completed purchase is recorded like a Pro purchase and
    /// confirmed by the server in a wait this model owns, so this returns as soon as the purchase does; both happen only while the
    /// buying account is active. Ask to Buy waits for approval without asking the server. A failed purchase may have charged, so it
    /// owes that account one session check. A purchase that starts forgets the account's earlier "not Ultra" and any wait that ran out.
    func buy() async {
        guard !isBuying else {
            Self.logger.info("⟦ULTRA⟧ buy: a purchase is already in flight")
            return
        }
        guard let account = activeAccount() else {
            Self.logger.info("⟦ULTRA⟧ buy: no active YourPods account")
            return
        }
        // Defence in depth: the view offers Subscribe only for Buy, and confirming (a purchase in memory, or RevenueCat saying paid) is
        // never Buy, so this also refuses a second purchase while one is being confirmed.
        guard state == .buy else {
            Self.logger.info("⟦ULTRA⟧ buy: the offer is not Buy for this account; not buying")
            return
        }
        let plan = planToBuy
        isBuying = true
        defer { isBuying = false }
        // A "not Ultra" answered, or a wait that ran out, before this payment says nothing about it: the purchase starts afresh, so it is
        // never overdue seconds after paying.
        remember(account) {
            $0.message = nil
            $0.sessionSaidNotUltra = false
            $0.waitTimedOut = false
        }
        let outcome = await dependencies.purchase(plan)
        let stillActive = activeAccount() == account
        Self.logger.info("⟦ULTRA⟧ buy (\(plan.rawValue, privacy: .public)): \(String(describing: outcome), privacy: .public)")
        switch outcome {
        case .purchased:
            remember(account) {
                $0.message = nil
                $0.confirming = .confirming(waitingForApproval: false)
            }
            guard stillActive else {
                Self.logger.info("⟦ULTRA⟧ buy: the active account changed during the purchase; it stays confirming for the buying account, unrecorded, and a session check confirms it when that account is active again")
                return
            }
            dependencies.recordPurchase(account)
            startConfirmation(for: account)
        case .pending:
            remember(account) {
                $0.message = nil
                $0.confirming = .confirming(waitingForApproval: true)
            }
        case .otherAccount:
            remember(account) { $0.message = .otherAccount }
        case .failed:
            remember(account) {
                $0.message = .purchaseFailed
                $0.owesSessionCheck = true
            }
        case .cancelled, .unavailable:
            break
        }
    }

    /// Restores purchases, one restore at a time. A completed restore is not a purchase. If RevenueCat now has the Ultra entitlement,
    /// the state is confirming and the purchase's confirmation wait runs, so Ultra comes on without leaving the sheet; but once a wait
    /// has already run out for the account in this launch (the overdue sheet), one session check takes its place: not Ultra leaves it
    /// overdue with no message. Otherwise one session check decides whether it found Ultra. A check that cannot be made says the restore
    /// could not check rather than that nothing was found.
    func restore() async {
        guard !isRestoring else {
            Self.logger.info("⟦ULTRA⟧ restore: a restore is already in flight")
            return
        }
        guard let account = activeAccount() else {
            Self.logger.info("⟦ULTRA⟧ restore: no active YourPods account")
            return
        }
        isRestoring = true
        defer { isRestoring = false }
        remember(account) { $0.message = nil }
        let outcome = await dependencies.restore()
        guard activeAccount() == account else {
            Self.logger.info("⟦ULTRA⟧ restore: the active account changed during the restore; its outcome is dropped")
            return
        }
        Self.logger.info("⟦ULTRA⟧ restore: \(String(describing: outcome), privacy: .public)")
        switch outcome {
        case .purchased:
            let entitled = dependencies.rcHasUltraEntitlement()
            if entitled, memories[account]?.waitTimedOut != true {
                Self.logger.info("⟦ULTRA⟧ restore: RevenueCat has Ultra; waiting for the server to confirm it")
                startConfirmation(for: account)
                return
            }
            guard let api = dependencies.sessionAPI() else {
                Self.logger.info("⟦ULTRA⟧ restore: no session client to ask; the restore could not check")
                remember(account) { $0.message = .restoreFailed }
                return
            }
            if entitled {
                Self.logger.info("⟦ULTRA⟧ restore: RevenueCat has Ultra and a wait has already run out; asking the session once")
            }
            switch await checkSessionOnce(account: account, api: api) {
            case .ultra:
                cancelConfirmation()
                await sessionSaidUltra(account: account)
            case .notUltra where entitled:
                Self.logger.info("⟦ULTRA⟧ restore: the server still does not say Ultra; staying overdue")
            case .notUltra:
                remember(account) { $0.message = .nothingToRestore }
            case .failed:
                remember(account) { $0.message = .restoreFailed }
            case .abandoned:
                Self.logger.info("⟦ULTRA⟧ restore: the session check was abandoned")
            }
        case .otherAccount:
            remember(account) { $0.message = .otherAccount }
        case .failed:
            remember(account) { $0.message = .restoreFailed }
        case .cancelled, .unavailable, .pending:
            break
        }
    }

    /// The app came to the foreground. Asks `/auth/session` once if a check is owed (`checkOwedSession`). It never fetches the offer.
    func appBecameActive() async {
        guard let account = activeAccount() else { return }
        _ = await checkOwedSession(account)
    }

    // MARK: - Deleting the account

    /// The active account's last good `GET /account/ultra` answer in this launch; nil when it has none. Read-only: the Delete My
    /// Account confirmation reads it when the profile being deleted is the active one.
    var activeAccountOffer: AccountUltraOffer? {
        dependencies.activeAccountID().flatMap { memories[$0]?.offer }
    }

    /// What the Delete My Account confirmation warns about, told to `show` as it becomes known. The confirmation
    /// draws the last line shown, and never waits for any of this.
    /// 1. At once: the line `remembered` gives. `remembered` is this launch's answer for the account being deleted, or nil when there
    ///    is none.
    /// 2. Then, always, one `GET /account/ultra` through `api`, the client the delete itself uses. A fresh answer replaces the line,
    ///    even with no line, so an answer remembered before a purchase cannot hide a warning.
    /// 3. No client, a failed fetch, or a cancelled one (the confirmation closed) keeps the line it had. Nothing is guessed.
    /// It never reads StoreKit or RevenueCat.
    static func loadAccountDeletionWarning(remembered: AccountUltraOffer?, api: (any UltraAccountAPI)?,
                                           show: (AccountDeletionWarning?) -> Void) async {
        show(remembered.flatMap(UltraOfferPolicy.deletionWarning(for:)))
        guard let api else {
            logger.info("⟦ULTRA⟧ delete: no account client; the billing warning stays as remembered")
            return
        }
        let answer: Result<AccountUltraOffer, Error>
        do {
            answer = .success(try await api.accountUltra())
        } catch {
            answer = .failure(error)
        }
        guard !Task.isCancelled else {
            logger.debug("⟦ULTRA⟧ delete: the confirmation closed before the answer arrived; its line is left as it was")
            return
        }
        switch answer {
        case .success(let offer):
            show(UltraOfferPolicy.deletionWarning(for: offer))
        case .failure(let error):
            logger.info("⟦ULTRA⟧ delete: could not ask how the account is billed; the billing warning stays as remembered: \(error.localizedDescription, privacy: .public)")
        }
    }

    /// Returns when the running confirmation wait, and the reload that follows it, has finished.
    func waitForConfirmationForTesting() async {
        await confirmation?.task.value
    }

    // MARK: - Account

    private func isActive(_ account: String) -> Bool {
        dependencies.activeAccountID() == account
    }

    /// The active account. A confirmation wait for any other account is cancelled; every account's memory is kept.
    private func activeAccount() -> String? {
        let account = dependencies.activeAccountID()
        if let running = confirmation, running.account != account {
            Self.logger.info("⟦ULTRA⟧ confirm: the active account changed; the wait ends and the purchase stays confirming for its account")
            cancelConfirmation()
        }
        return account
    }

    private func remember(_ account: String, _ change: (inout AccountMemory) -> Void) {
        change(&memories[account, default: AccountMemory()])
    }

    /// Whether the listener has paid for Ultra and the server has not said so yet: RevenueCat has the entitlement and the session does
    /// not say Ultra. Never true once the session says Ultra, so a subscriber's lasting entitlement asks nothing.
    private func paidAwaitingServer() -> Bool {
        dependencies.rcHasUltraEntitlement() && !dependencies.sessionSaysUltra()
    }

    // MARK: - Offer

    /// Fetches the offer for the active `account`, whatever the minute says. A failed fetch keeps the last answer. An answer
    /// that arrives after another account became active is dropped (the client may have sent the newer account's credentials),
    /// and like a cancelled fetch (Settings went away) it gives back the minute it took, so that account fetches when it next
    /// appears. True when a new answer was stored.
    @discardableResult
    private func fetchOffer(for account: String) async -> Bool {
        guard isActive(account) else { return false }
        guard let api = dependencies.offerAPI() else {
            Self.logger.info("⟦ULTRA⟧ offer: no client for the active account; nothing fetched")
            return false
        }
        let previousFetch = memories[account]?.lastFetch
        let generation = (memories[account]?.fetchGeneration ?? 0) + 1
        let stamp = dependencies.now()
        remember(account) {
            $0.fetchGeneration = generation
            $0.lastFetch = stamp
        }
        /// Puts back the minute this fetch took, unless a later fetch has taken it since.
        func giveBackTheMinute() {
            remember(account) { if $0.fetchGeneration == generation { $0.lastFetch = previousFetch } }
        }
        let code = await dependencies.storefrontCountryCode()
        let answer: Result<AccountUltraOffer, Error>
        do {
            answer = .success(try await api.accountUltra())
        } catch {
            answer = .failure(error)
        }
        guard isActive(account) else {
            Self.logger.info("⟦ULTRA⟧ offer: another account became active during the fetch; its answer is dropped")
            giveBackTheMinute()
            return false
        }
        switch answer {
        case .success(let offer):
            remember(account) {
                $0.offer = offer
                $0.storefrontIsUS = UltraOfferPolicy.isUSStorefront(code)
            }
            return true
        case .failure(let error) where Self.isCancellation(error):
            Self.logger.info("⟦ULTRA⟧ offer: fetch cancelled; the next appearance may fetch again")
            giveBackTheMinute()
            return false
        case .failure(let error):
            Self.logger.info("⟦ULTRA⟧ offer: fetch failed, keeping the last answer: \(error.localizedDescription, privacy: .public)")
            return false
        }
    }

    /// A request that was cancelled rather than answered: the task's own cancellation, URLSession's, or the YourPods client's
    /// mapping of URLSession's.
    private static func isCancellation(_ error: Error) -> Bool {
        error is CancellationError || (error as? URLError)?.code == .cancelled
            || (error as? YourPodsProError) == .requestCancelled
    }

    // MARK: - Confirmation

    /// Starts the wait for the server to confirm `account`'s purchase. It runs in a task this model owns, cancelled when the
    /// active account changes; with no session client it stays confirming until a later session check. The account's memory says that
    /// it runs and, when it ends, whether it ran out; only this wait clears what it set.
    private func startConfirmation(for account: String) {
        guard let api = dependencies.sessionAPI() else {
            Self.logger.info("⟦ULTRA⟧ confirm: no session client; staying confirming until a later session check")
            return
        }
        cancelConfirmation()
        let id = UUID()
        remember(account) {
            $0.waitTimedOut = false
            $0.runningWait = id
        }
        let task = Task { [weak self] in
            guard let self else { return }
            let outcome = await ProConfirmation.wait(
                api: api, delays: Self.confirmDelays, sleep: dependencies.sleep, checkFirst: true,
                isStillCurrent: { [weak self] in !Task.isCancelled && (self?.isActive(account) ?? false) },
                apply: { [weak self] session in
                    self?.dependencies.applySession(session)
                    if !session.isUltra { self?.remember(account) { $0.sessionSaidNotUltra = true } }
                },
                until: { $0.isUltra })
            switch outcome {
            case .confirmed:
                await sessionSaidUltra(account: account)
            case .timedOut:
                Self.logger.info("⟦ULTRA⟧ confirm: the server has not confirmed Ultra yet; staying confirming, now overdue")
            case .abandoned:
                Self.logger.info("⟦ULTRA⟧ confirm: the wait ended early; the purchase stays confirming for its account")
            }
            remember(account) {
                guard $0.runningWait == id else { return }
                $0.runningWait = nil
                if outcome == .timedOut { $0.waitTimedOut = true }
            }
            if confirmation?.id == id { confirmation = nil }
        }
        confirmation = (id, account, task)
    }

    private func cancelConfirmation() {
        confirmation?.task.cancel()
        confirmation = nil
    }

    /// Asks `/auth/session` once for `account` and applies the answer; "not Ultra" is remembered for the account. `.abandoned` when the
    /// account changed meanwhile or the request was cancelled; `.failed` when it could not be answered.
    private func checkSessionOnce(account: String, api: any YourPodsAccountAPI) async -> SessionAnswer {
        guard isActive(account) else { return .abandoned }
        let session: ProSessionResponse
        do {
            session = try await api.validateSession()
        } catch {
            if Self.isCancellation(error) { return .abandoned }
            Self.logger.info("⟦ULTRA⟧ session check failed: \(error.localizedDescription, privacy: .public)")
            return .failed
        }
        guard isActive(account) else { return .abandoned }
        dependencies.applySession(session)
        if !session.isUltra { remember(account) { $0.sessionSaidNotUltra = true } }
        return session.isUltra ? .ultra : .notUltra
    }

    /// Asks `/auth/session` once for `account` when a check is owed, as the next Settings appearance or return to the foreground does:
    /// a purchase is being confirmed, RevenueCat says the listener has paid and the session does not say Ultra, or a failed
    /// purchase left one check owed (used here). While a confirmation wait runs, the wait does the asking. Overlapping calls send one
    /// check. A check owed only because the account is paid and awaiting the server waits `minimumAwaitingServerCheckInterval` after
    /// the last one this sent for the account; the other two are asked as soon as they are owed.
    private func checkOwedSession(_ account: String) async -> OwedCheck {
        let owedAfterFailure = memories[account]?.owesSessionCheck == true
        let purchaseInMemory = memories[account]?.confirming != nil
        guard purchaseInMemory || paidAwaitingServer() || owedAfterFailure else { return .none }
        guard confirmation == nil else {
            Self.logger.debug("⟦ULTRA⟧ confirm: the wait is still running and does the asking")
            return .none
        }
        guard sessionCheckInFlight != account else {
            Self.logger.debug("⟦ULTRA⟧ confirm: a session check is already in flight")
            return .handled
        }
        guard let api = dependencies.sessionAPI() else { return .none }
        let now = dependencies.now()
        if !purchaseInMemory, !owedAfterFailure, let last = memories[account]?.lastOwedCheck,
           now.timeIntervalSince(last) < Self.minimumAwaitingServerCheckInterval {
            Self.logger.debug("⟦ULTRA⟧ confirm: paid, awaiting the server; asked less than a minute ago")
            return .tooSoon
        }
        if owedAfterFailure {
            Self.logger.info("⟦ULTRA⟧ buy: the failed purchase's one session check")
            remember(account) { $0.owesSessionCheck = false }
        }
        remember(account) { $0.lastOwedCheck = now }
        return await sendSessionCheck(account, api: api) == .ultra ? .handled : .sent
    }

    /// The answer just fetched for `account` shows a live subscription while the session does not say Ultra: the session may be stale,
    /// so `/auth/session` is asked once. Only `settingsAppeared()` calls this, after its own fetch and only if it has not asked already,
    /// never the reload that follows a session saying Ultra: so each fetched answer prompts at most one check, fetches are a minute
    /// apart, and a check can never prompt another.
    private func checkStaleSession(_ account: String) async {
        guard let subscription = memories[account]?.offer?.subscription, Self.isLive(subscription),
              !dependencies.sessionSaysUltra(), confirmation == nil, sessionCheckInFlight != account,
              let api = dependencies.sessionAPI() else { return }
        Self.logger.info("⟦ULTRA⟧ offer: a live subscription, but the session does not say Ultra; asking the session once")
        _ = await sendSessionCheck(account, api: api)
    }

    /// A live subscription: `active`, `trialing` or `past_due`.
    private static func isLive(_ subscription: AccountUltraOffer.Subscription) -> Bool {
        ["active", "trialing", "past_due"].contains(subscription.status ?? "")
    }

    /// Sends one session check for `account`, marked in flight so overlapping calls send none, and runs the session-said-Ultra path
    /// when it says Ultra.
    private func sendSessionCheck(_ account: String, api: any YourPodsAccountAPI) async -> SessionAnswer {
        sessionCheckInFlight = account
        defer { if sessionCheckInFlight == account { sessionCheckInFlight = nil } }
        let answer = await checkSessionOnce(account: account, api: api)
        if answer == .ultra { await sessionSaidUltra(account: account) }
        return answer
    }

    /// The session said Ultra for `account`: its confirming ends, a check owed after a failed purchase and the failure's text go with
    /// it, and its offer is reloaded once, whatever the minute says. The minute is cleared with it, so a reload that is skipped,
    /// dropped or cancelled leaves the next appearance to fetch.
    private func sessionSaidUltra(account: String) async {
        Self.logger.info("⟦ULTRA⟧ confirm: the server says Ultra; reloading the offer")
        remember(account) {
            $0.confirming = nil
            $0.owesSessionCheck = false
            $0.waitTimedOut = false
            $0.sessionSaidNotUltra = false
            $0.message = nil
            $0.lastFetch = nil
        }
        await fetchOffer(for: account)
    }
}
