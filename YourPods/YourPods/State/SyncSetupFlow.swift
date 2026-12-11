import Foundation
import Observation
import os

/// Which way into the sync setup the listener came ("One flow everywhere").
enum SyncSetupEntry: Equatable, Sendable {
    /// First launch. "Keep it on this iPhone" and "Not now" land in Vault.
    case onboarding
    /// Settings → Manage Profiles → Add Account. Creates a separate profile.
    /// `offersLocal`: no Vault profile exists yet. `hasYourPodsProfile`: one YourPods profile per device, as before.
    case addAccount(offersLocal: Bool, hasYourPodsProfile: Bool)
    /// The Vault profile's Connect to Sync. No local choice; the library goes to the sync account.
    /// `hasYourPodsProfile`: one YourPods profile per device here too, so a second account is never signed in.
    case connectVault(profileID: String, podcastCount: Int, hasYourPodsProfile: Bool = false)
}

/// What the YourPods account form is for.
enum AccountIntent: Equatable, Sendable {
    /// Start with Sync: create an account; the device's proof unlocks it.
    case createForSync
    /// The Pro tier: create an account, then buy Pro. The purchase needs the account.
    case createForPro
    /// The Ultra plan: create an account, then the held account's Ultra route ("Getting to Ultra").
    case createForUltra
    /// "Already have an account? Sign in". No paywall before the server answers.
    case signIn
}

/// A note shown on the YourPods card.
enum YourPodsCardNotice: Equatable, Sendable {
    /// The signed-in account is pending and nothing on this device unlocked it.
    case needsUnlockOrPro
}

/// One screen of the flow.
enum SyncSetupStep: Equatable, Sendable {
    /// Screen 2: where should your podcasts live?
    case choose
    /// Screen 2b: which sync.
    case chooseSync
    /// Screen 3a: the YourPods card.
    case yourPods(YourPodsCardNotice?)
    /// Screen 3b: the own-server list.
    case ownServer
    case serverForm(OwnServerKind)
    case account(AccountIntent)
    /// Onboarding only: an unlocked, non-Pro account just signed in and connected. Today's skippable Pro offer, once.
    case proOffer
    /// The held account has Ultra beside the listener's own sync: keep that sync and use YourPods for Ultra only, or move the
    /// library to YourPods. Nothing is connected until the listener chooses.
    case ultraChoice(UltraChoiceOffer)
    /// After a library moved from a server: this app no longer updates `host`.
    case movedNotice(host: String)
}

/// What the unlock sheet was opened for, so an unlock continues there.
enum UnlockContinuation: Equatable, Sendable {
    case serverForm(OwnServerKind)
    case startWithSync
    /// The Sync Unlock bought from the warning on the Ultra choice: back to the choice, with the offer asked again.
    case ultraChoice
}

/// Where a Vault library goes on Connect to Sync.
enum LibraryPlacement: Equatable, Sendable {
    /// The Vault profile becomes the sync profile and its library is uploaded. The default.
    case merge
    /// A second profile, as Add Account makes.
    case separate
}

/// Which profile a connection writes.
enum ConnectTarget: Equatable, Sendable {
    case newProfile
    case promote(vaultProfileID: String)
    /// Saves the YourPods profile, does not activate it, sets the Ultra-only mode. Never syncs.
    /// `acknowledgedSyncUnlock`: the listener pressed Continue with the Sync Unlock warning on screen.
    case ultraOnly(acknowledgedSyncUnlock: Bool)
    /// Saves the YourPods profile inactive, then moves the active profile's library into it.
    case moveLibrary
}

/// How the flow ended.
enum SyncSetupFinish: Equatable, Sendable {
    /// Onboarding: create the Vault profile and go to the app. Add Account: add a Vault profile.
    case vault
    /// A sync profile is active and has synced once.
    case connected
    /// Closed with nothing changed. Onboarding returns to the welcome screen.
    case cancelled
    /// The YourPods account is saved for Ultra only. The sync profile did not change.
    case ultraOnly
}

/// A signed-in YourPods account the flow holds between screens. The connector keeps its client and password.
struct AccountSession: Equatable, Sendable {
    let id: UUID
    let email: String
    /// After any proof: `pending`, `sync`, `pro`, or nil from a server that omits the tier.
    let tier: String?
    let isPro: Bool

    /// Sync works for this account now. A server that sends no tier counts as unlocked, as
    /// `EntitlementStore.recordAccountTier` records no verdict for it.
    var isUnlocked: Bool { isPro || tier != "pending" }

    /// The same account with a newer tier.
    func with(tier: String?, isPro: Bool) -> AccountSession {
        AccountSession(id: id, email: email, tier: tier, isPro: isPro)
    }
}

/// What a YourPods sign-in (or a held account's proof) came to.
enum AccountSignInOutcome: Equatable, Sendable {
    /// Unlocked: connect next.
    case ready(AccountSession)
    /// Pending, and no proof on this device unlocked it: back to the YourPods card.
    case needsUnlockOrPro(AccountSession)
    /// Our server refused this device's proof. Shown under the form.
    case refused(String)
    /// Firebase, the network or the session failed. Shown under the form.
    case failed(String)
}

/// What a Pro purchase came to.
enum ProPurchaseOutcome: Equatable, Sendable {
    case purchased(AccountSession)
    case cancelled
    case failed(String)
    /// A TestFlight build sells Pro only to an account the server allows, and it does not allow this one.
    case notSold
}

/// What an Ultra purchase in the setup flow came to.
enum UltraSetupPurchaseOutcome: Equatable, Sendable {
    case purchased(AccountSession)
    /// Ask to Buy: the purchase waits for approval. The account stays held on the card.
    case pending
    case cancelled
    case failed(String)
}

/// What the gPodder and Nextcloud forms collect.
struct ServerForm: Equatable, Sendable {
    let kind: OwnServerKind
    var profileName: String
    var serverURL: String
    var username: String
    var password: String
    var deviceID: String
    var authMethod: AuthMethod

    /// Nextcloud and other gPodder servers are `.gpodder`; gpodder.net is `.gpodderNet`. No new profile type.
    var profileType: ProfileType { kind == .gpodderNet ? .gpodderNet : .gpodder }
    var flavor: GPodderClient.ServerFlavor { kind == .gpodderNet ? .gpodderNet : .nextcloud }
    var trimmedURL: String { serverURL.trimmingCharacters(in: .whitespacesAndNewlines) }
    var trimmedUsername: String { username.trimmingCharacters(in: .whitespacesAndNewlines) }
    var effectiveDeviceID: String {
        let trimmed = deviceID.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? "yourpods-ios" : trimmed
    }
    var effectiveName: String {
        let trimmed = profileName.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmed.isEmpty { return trimmed }
        return kind == .gpodderNet ? "gpodder.net" : trimmedUsername
    }
    /// The server's host, for "will be uploaded to <host>".
    var host: String { URL(string: trimmedURL)?.host() ?? trimmedURL }
    /// Address, username and password are all there.
    var isComplete: Bool { !trimmedURL.isEmpty && !trimmedUsername.isEmpty && !password.isEmpty }

    /// The client for this form. Plain HTTP stays allowed for self-hosted servers on a local network.
    func makeClient(session: URLSession = .shared) -> GPodderClient {
        GPodderClient(baseUrl: trimmedURL, username: trimmedUsername, password: password,
                      deviceId: effectiveDeviceID, flavor: flavor, session: session)
    }

    /// The profile this form saves.
    func makeProfile(id: String = UUID().uuidString) -> ServerProfile {
        ServerProfile(id: id, name: effectiveName, baseUrl: trimmedURL, username: trimmedUsername,
                      deviceId: effectiveDeviceID, profileType: profileType, authMethod: authMethod)
    }
}

/// Everything the flow asks of the app. `SyncSetupConnector` in the app, `FakeSyncSetupServices` in tests.
@MainActor
protocol SyncSetupServices: AnyObject {
    /// Whether any source unlocks sync (`EntitlementStore.syncUnlocked`).
    var syncUnlocked: Bool { get }
    /// Whether this build sells Pro (`EntitlementStore.proPurchaseAvailable`).
    var proPurchaseAvailable: Bool { get }
    /// Connection check, then a new profile or the promoted Vault profile, then one sync. Throws to keep the form.
    func connectServer(_ form: ServerForm, target: ConnectTarget) async throws
    /// Create or sign in, the session, this device's proof, RevenueCat's identity. Saves no profile. The connector drops
    /// any account it still holds before it holds a new one, and signs that one out unless a saved YourPods profile uses
    /// it. It refuses a second YourPods account on a device.
    ///
    /// `plan` is the plan chosen before there was an account. With an Ultra plan (or a session that says Ultra) beside the
    /// listener's own sync, the connector applies no Pro verdict to the active profile and sends no proof until the listener has
    /// chosen how to use Ultra.
    func signIn(_ intent: AccountIntent, email: String, password: String, plan: SetupPlan?) async -> AccountSignInOutcome
    /// Sends this device's proof for the held pending account (after the unlock sheet).
    func sendHeldProof(_ account: AccountSession) async -> AccountSignInOutcome
    /// Buys Pro for the held account.
    func buyPro(_ account: AccountSession) async -> ProPurchaseOutcome
    /// A TestFlight or development build, which picks the wording of the "not yet" line.
    var isSandboxBuild: Bool { get }
    /// What choosing Ultra does for the held account: connect, buy, or nothing.
    func ultraRoute(for account: AccountSession) async -> SetupUltraRoute
    /// Buys Ultra's `plan` for the held account.
    func buyUltra(_ account: AccountSession, plan: UltraPlan) async -> UltraSetupPurchaseOutcome
    /// Saves and wires the YourPods profile (new, or the promoted Vault profile), then one sync. `.ultraOnly` saves it inactive and
    /// sets the Ultra-only mode; `.moveLibrary` saves it inactive and moves the active library into it.
    func connectAccount(_ account: AccountSession, target: ConnectTarget) async throws
    /// The choice to show before the held account is connected, or nil for today's flow.
    func ultraChoiceOffer(for account: AccountSession) -> UltraChoiceOffer?
    /// Forgets a held account the listener walked away from, and signs it out unless a saved YourPods profile uses that
    /// account.
    func discardHeldAccount() async
}

/// The sync-setup flow: every step and every decision, with no UI and no I/O of its own.
@Observable
@MainActor
final class SyncSetupFlow {
    private static let logger = Logger(subsystem: "com.yourpods", category: "sync-setup")

    let entry: SyncSetupEntry
    private(set) var step: SyncSetupStep {
        didSet {
            // The card is where choices are explicit: a plan remembered before it never outlives it.
            if case .yourPods = step { plan = nil }
        }
    }
    /// Bound to the unlock sheet. Not Now sets it false and changes nothing else.
    var isUnlockPresented = false
    private(set) var isWorking = false
    /// Shown on the current screen; cleared by the next action.
    private(set) var errorMessage: String?
    /// A requested ending. Successful delivery is one-shot; failed local completion clears it for retry.
    private(set) var finish: SyncSetupFinish?
    private var completionReported = false
    /// Connect to Sync with podcasts in the library: set by the merge question before submitting.
    var placement: LibraryPlacement = .merge
    /// What the unlock sheet is open for. It must NOT be cleared when `isUnlockPresented` goes false: the sheet
    /// dismisses itself before it calls `onUnlocked`, so `unlockSucceeded()` still needs it. `back()`, `notNow()` and
    /// `unlockSucceeded()` clear it; the next unlock request replaces it.
    private(set) var pendingUnlock: UnlockContinuation?
    /// A signed-in account waiting on the YourPods card (pending with no proof, or a Pro purchase not made).
    private(set) var heldAccount: AccountSession?
    /// The plan chosen before there was an account, so the account step never asks twice.
    private(set) var plan: SetupPlan?
    /// The line on the card's Ultra tier, for the held account. Get Ultra stays beside it, except while a purchase waits for
    /// approval (`YourPodsCardScreen.showsGetUltra(under:)`).
    private(set) var ultraNotice: SetupUltraNotice?
    /// The card's "Choose your plan" question, for the held account, while the yearly plan is offered (`SetupUltraRoute.choosePlan`).
    /// A pick (`buyUltra(plan:)`) or Cancel (`cancelUltraPlanChoice()`) clears it, and it goes with the held account.
    private(set) var ultraPlanChoice: UltraPlanChoice?

    @ObservationIgnored private let services: any SyncSetupServices

    init(entry: SyncSetupEntry, services: any SyncSetupServices, startAt: SyncSetupStep = .choose) {
        self.entry = entry
        self.services = services
        // Screen 2 asks "keep it here, or sync?". An entry with no local choice has nothing to ask there, so it opens on
        // the sync choice.
        self.step = startAt == .choose && !Self.offersLocal(entry) ? .chooseSync : startAt
        switch startAt {
        case .account(.createForPro): plan = .pro
        case .account(.createForUltra): plan = .ultra
        default: plan = nil
        }
    }

    /// Delivery completes only after the presenter's local commit. A failed ending stays on the
    /// current screen with its error and can be selected again; overlapping delivery is ignored.
    func reportFinish(using completion: @MainActor (SyncSetupFinish) async throws -> Void) async {
        guard let finish, !completionReported, !isWorking else { return }
        isWorking = true
        errorMessage = nil
        defer { isWorking = false }
        do {
            try Task.checkCancellation()
            try await completion(finish)
            // The callback returned a confirmed local receipt (and may already have dismissed).
            // A cancellation racing that return must not turn it into another creation on retry.
            completionReported = true
        } catch {
            self.finish = nil
            errorMessage = error.localizedDescription
            Self.logger.error("⟦setup⟧ local completion failed: \(error.localizedDescription)")
        }
    }

    // MARK: - What this entry offers

    var offersLocal: Bool { Self.offersLocal(entry) }

    private static func offersLocal(_ entry: SyncSetupEntry) -> Bool {
        switch entry {
        case .onboarding: true
        case .addAccount(let offersLocal, _): offersLocal
        case .connectVault: false
        }
    }

    var yourPodsAlreadyAdded: Bool {
        switch entry {
        case .addAccount(_, let hasYourPods), .connectVault(_, _, let hasYourPods): hasYourPods
        case .onboarding: false
        }
    }

    /// Connect to Sync with podcasts in the library asks merge or keep separate before connecting, whatever the plan: an
    /// Ultra plan may still end on the card, where Start with Sync connects by the answer. When the Ultra choice appears, it decides
    /// and the earlier answer is dropped.
    var asksWhereTheLibraryGoes: Bool {
        if case .connectVault(_, let count, _) = entry { return count > 0 }
        return false
    }

    var target: ConnectTarget {
        if case .connectVault(let id, _, _) = entry, placement == .merge { return .promote(vaultProfileID: id) }
        return .newProfile
    }

    // MARK: - Screen 2

    /// "Keep it on this device": ends the flow in Vault, where this entry offers it.
    func chooseLocal() {
        guard !isWorking else { return }
        errorMessage = nil
        guard offersLocal else {
            Self.logger.debug("⟦setup⟧ chooseLocal ignored: this entry offers no local choice")
            return
        }
        end(.vault)
    }

    /// "Sync to other devices": screen 2b, YourPods or my own server.
    func chooseSync() {
        errorMessage = nil
        step = .chooseSync
    }

    /// Whether Back has somewhere to go. Onboarding's screen 2 goes back to the welcome page; a sheet's first screen
    /// has only Not Now.
    var canGoBack: Bool {
        switch step {
        case .choose: entry == .onboarding
        case .chooseSync: offersLocal
        // The account is bought and held at the choice, and the library moved at the notice: there is nothing to go back to.
        case .ultraChoice, .movedNotice: false
        default: true
        }
    }

    /// Opens the YourPods card, unless one YourPods profile is already on this device.
    func chooseYourPods() {
        guard !yourPodsAlreadyAdded else {
            Self.logger.debug("⟦setup⟧ chooseYourPods ignored: a YourPods profile is already added")
            return
        }
        errorMessage = nil
        step = .yourPods(nil)
    }

    /// Opens the own-server list.
    func chooseOwnServer() {
        errorMessage = nil
        step = .ownServer
    }

    // MARK: - Screen 3b

    /// The unlock sheet opens after a server type is picked, before any server detail.
    func pickServer(_ kind: OwnServerKind) {
        errorMessage = nil
        if services.syncUnlocked {
            step = .serverForm(kind)
        } else {
            askToUnlock(.serverForm(kind))
        }
    }

    // MARK: - Screen 3a

    /// "Start with Sync": the unlock sheet first when this device holds no unlock, then the create form, or the
    /// held account's proof.
    func startWithSync() async {
        guard !isWorking else {
            Self.logger.debug("⟦setup⟧ startWithSync ignored: a call is already in flight")
            return
        }
        errorMessage = nil
        if let held = heldAccount, held.isUnlocked {
            await working { await connect(held, offerPro: false) }
            return
        }
        guard services.syncUnlocked else {
            Self.logger.debug("⟦setup⟧ startWithSync: locked, opening the unlock sheet")
            askToUnlock(.startWithSync)
            return
        }
        await continueWithSync()
    }

    /// The Pro choice: the held account buys directly; otherwise an account is created first.
    func startPro() async {
        guard !isWorking else {
            Self.logger.debug("⟦setup⟧ startPro ignored: a call is already in flight")
            return
        }
        // A second request in the same subscription group must not start while Ultra's waits for Ask to Buy (the card's Pro button
        // is off then too, `YourPodsCardScreen.proButtonDisabled`). Start with Sync stays available.
        guard ultraNotice != .waitingForApproval else {
            Self.logger.info("⟦setup⟧ startPro ignored: the held account's Ultra purchase waits for approval")
            return
        }
        errorMessage = nil
        if let held = heldAccount, held.isPro {
            // A held Pro account is only waiting for its profile (a connect failed): connect it, never buy twice.
            await working { await connect(held, offerPro: false) }
            return
        }
        // Every build offers Pro here: a TestFlight build, which runs on iPhone and iPad, sells it
        // to an account the server allows, and `services.buyPro` asks the server before buying (`.notSold`).
        plan = .pro
        if let held = heldAccount {
            await working { await buyPro(held) }
            return
        }
        step = .account(.createForPro)
    }

    /// The Ultra choice: the held account follows its Ultra route; otherwise an account is created first.
    /// It does not ask `proPurchaseAvailable`: TestFlight may sell Ultra to an allowlisted account.
    func startUltra() async {
        guard !isWorking else {
            Self.logger.debug("⟦setup⟧ startUltra ignored: a call is already in flight")
            return
        }
        errorMessage = nil
        ultraNotice = nil
        ultraPlanChoice = nil
        plan = .ultra
        if let held = heldAccount {
            await working { await continueToUltra(held) }
            return
        }
        step = .account(.createForUltra)
    }

    /// The pick in the card's "Choose your plan" question: buys that plan for the held account, then connects it, as Buy does. It does
    /// not ask whether the question is still up: the dialog may clear it as it closes, before this runs.
    func buyUltra(plan: UltraPlan) async {
        guard !isWorking else {
            Self.logger.debug("⟦setup⟧ buyUltra(plan:) ignored: a call is already in flight")
            return
        }
        guard let held = heldAccount else {
            Self.logger.info("⟦setup⟧ buyUltra(plan:) ignored: no account is held")
            ultraPlanChoice = nil
            return
        }
        errorMessage = nil
        ultraPlanChoice = nil
        // The question held the account on the card, whose step forgot the plan: Ultra is remembered again, so a sign-in again from
        // the Ultra choice after this purchase returns to that choice, as after Buy.
        self.plan = .ultra
        await working { await buyUltra(held, plan: plan) }
    }

    /// Cancel in the card's "Choose your plan" question, and the dialog's own dismissal (which also runs as a pick closes it): clears
    /// the question and buys nothing itself; the account stays held on the card.
    func cancelUltraPlanChoice() {
        guard ultraPlanChoice != nil else {
            Self.logger.debug("⟦setup⟧ cancelUltraPlanChoice ignored: no plan question is up")
            return
        }
        Self.logger.info("⟦setup⟧ the Ultra plan question closed; the account stays held")
        ultraPlanChoice = nil
    }

    /// "Already have an account? Sign in".
    func signIn() {
        errorMessage = nil
        step = .account(.signIn)
    }

    // MARK: - The unlock sheet

    /// The sheet's `onUnlocked`. Continues where the sheet was opened; with nothing pending, does nothing.
    func unlockSucceeded() async {
        guard !isWorking else {
            Self.logger.debug("⟦setup⟧ unlockSucceeded ignored: a call is already in flight")
            return
        }
        guard let continuation = pendingUnlock else {
            Self.logger.debug("⟦setup⟧ unlockSucceeded ignored: nothing was waiting on the sheet")
            return
        }
        pendingUnlock = nil
        switch continuation {
        case .serverForm(let kind): step = .serverForm(kind)
        case .startWithSync: await continueWithSync()
        case .ultraChoice:
            // Back to the choice with the offer asked again, so the warning goes at once. Never `continueWithSync`:
            // it would settle the sign-in and send this device's proof to our server.
            guard case .ultraChoice = step, let held = heldAccount, let fresh = services.ultraChoiceOffer(for: held) else {
                Self.logger.info("⟦setup⟧ the Sync Unlock was bought from the Ultra choice, which is no longer up: nothing to redraw")
                return
            }
            step = .ultraChoice(fresh)
        }
    }

    // MARK: - Ways out

    /// One step back, dropping a held account when leaving the YourPods card. From the first screen it cancels.
    func back() async {
        guard !isWorking else {
            Self.logger.debug("⟦setup⟧ back ignored: a call is already in flight")
            return
        }
        errorMessage = nil
        pendingUnlock = nil
        switch step {
        case .choose:
            end(.cancelled)
        case .chooseSync:
            if offersLocal { step = .choose } else { end(.cancelled) }
        case .yourPods, .ownServer:
            await dropHeldAccount()
            step = .chooseSync
        case .serverForm:
            step = .ownServer
        case .account:
            step = .yourPods(nil)
        case .proOffer:
            end(.connected)
        case .ultraChoice, .movedNotice:
            Self.logger.debug("⟦setup⟧ back ignored: the Ultra choice and the after-move notice have no Back")
        }
    }

    // MARK: - The Ultra choice

    /// Whether the current screen has Not Now. Not at the choice when keeping would need the Sync Unlock (leaving would set the mode
    /// with the warning unconfirmed, or throw the purchase away), and not at the after-move notice, which has its own Done.
    var offersNotNow: Bool {
        switch step {
        case .ultraChoice(let offer): offer.dismissalKeeps || !offer.keepAllowed
        case .movedNotice: false
        default: true
        }
    }

    /// "Continue" on the choice screen, with the option that was drawn as selected.
    ///
    /// "Keep" saves the YourPods account for Ultra only and ends `.ultraOnly`; Continue with the warning on screen acknowledges it.
    /// "Move" promotes the offer's Vault profile, or moves the active library into the YourPods profile; after a move from a server
    /// the notice follows. A failure stays on the choice with the account held.
    func chooseUltra(_ choice: UltraChoice) async {
        guard case .ultraChoice(let offer) = step, !isWorking else {
            Self.logger.debug("⟦setup⟧ chooseUltra ignored: not on the Ultra choice, or already working")
            return
        }
        guard let account = heldAccount else {
            Self.logger.error("⟦setup⟧ chooseUltra ignored: no account is held")
            return
        }
        errorMessage = nil
        switch choice {
        case .keep:
            guard offer.keepAllowed else {
                Self.logger.info("⟦setup⟧ chooseUltra(.keep) ignored: only Move is offered beside the active profile")
                return
            }
            await working { await keepForUltraOnly(account, acknowledgedSyncUnlock: offer.keepNeedsSyncUnlock) }
        case .move:
            await working { await moveLibrary(account, offer: offer) }
        }
    }

    /// The listener changed the pick on the choice screen: a failure line was about the other option, so it goes. Nothing else changes.
    func ultraPickChanged() {
        errorMessage = nil
    }

    /// "Done" on the after-move notice: the library moved, so the flow ends connected.
    func movedNoticeClosed() {
        guard case .movedNotice = step else {
            Self.logger.debug("⟦setup⟧ movedNoticeClosed ignored: the notice is not up")
            return
        }
        end(.connected)
    }

    /// "Unlock Sync" under the warning on the choice screen: the unlock sheet, which returns to the choice.
    func unlockSyncFromTheChoice() {
        guard case .ultraChoice = step, !isWorking else {
            Self.logger.debug("⟦setup⟧ unlockSyncFromTheChoice ignored: not on the Ultra choice, or already working")
            return
        }
        errorMessage = nil
        askToUnlock(.ultraChoice)
    }

    /// "Not now" anywhere: onboarding lands in Vault with nothing lost; elsewhere the flow closes. At the
    /// Pro offer the account is already connected, so it ends `.connected`, never `.vault`.
    func notNow() async {
        guard !isWorking else {
            Self.logger.debug("⟦setup⟧ notNow ignored: a call is already in flight")
            return
        }
        pendingUnlock = nil
        if step == .proOffer {
            end(.connected)
            return
        }
        if case .movedNotice = step {
            Self.logger.debug("⟦setup⟧ notNow ignored: the after-move notice ends only by its Done")
            return
        }
        // Leaving the Ultra choice. Same server, only Move: discarded as today, so nobody is forced to move. After a
        // converted Vault (`movingOnly`) the same discard leaves the account signed in: the converted profile uses it.
        if case .ultraChoice(let offer) = step, offer.keepAllowed {
            guard offer.dismissalKeeps, let account = heldAccount else {
                Self.logger.info("⟦setup⟧ notNow ignored: keeping would need the Sync Unlock, so the listener chooses with the warning")
                return
            }
            // Leaving keeps the listener's sync and turns Ultra on. It never discards or signs out the account.
            errorMessage = nil
            await working { await keepForUltraOnly(account, acknowledgedSyncUnlock: false) }
            return
        }
        await dropHeldAccount()
        end(entry == .onboarding ? .vault : .cancelled)
    }

    /// The skippable Pro offer was closed: the account is connected either way.
    func proOfferClosed() {
        end(.connected)
    }

    /// Drops a held account the way Back and Not Now do, without ending the flow. The view calls it when it goes
    /// away with no `finish` (a swipe-down dismissal), so no signed-in account is left behind with no profile.
    func discardHeldAccountIfAny() async {
        await dropHeldAccount()
    }

    // MARK: - Submitting

    /// Checks and saves the server. A failure keeps the form and shows the message.
    func submitServer(_ form: ServerForm) async {
        guard case .serverForm = step, !isWorking else {
            Self.logger.debug("⟦setup⟧ submitServer ignored: not on a server form, or already working")
            return
        }
        errorMessage = nil
        guard services.syncUnlocked else {
            Self.logger.info("⟦setup⟧ submitServer: the unlock was lost mid-flow, reopening the sheet")
            askToUnlock(.serverForm(form.kind))
            return
        }
        await working {
            do {
                try await services.connectServer(form, target: target)
                end(.connected)
            } catch {
                Self.logger.error("⟦setup⟧ connecting the server failed: \(error.localizedDescription)")
                errorMessage = error.localizedDescription
            }
        }
    }

    /// Signs in or creates the account for the current form, then moves on by the outcome.
    func submitAccount(email: String, password: String) async {
        guard case .account(let intent) = step, !isWorking else {
            Self.logger.debug("⟦setup⟧ submitAccount ignored: not on an account form, or already working")
            return
        }
        errorMessage = nil
        // A new sign-in replaces any held account: the connector lets go of it first, signing it out unless a saved YourPods
        // profile uses that account.
        heldAccount = nil
        ultraNotice = nil
        ultraPlanChoice = nil
        await working {
            await handle(await services.signIn(intent, email: email, password: password, plan: plan), intent: intent)
        }
    }

    // MARK: - Private

    private func askToUnlock(_ continuation: UnlockContinuation) {
        Self.logger.info("⟦setup⟧ opening the unlock sheet")
        pendingUnlock = continuation
        isUnlockPresented = true
    }

    /// Runs `body` with `isWorking` set, then puts the flag back as it was, so a nested call cannot clear it early.
    private func working(_ body: () async -> Void) async {
        let was = isWorking
        isWorking = true
        await body()
        isWorking = was
    }

    /// The only place `finish` is set, and it is set once: a second ending (a late result, a double tap) is ignored.
    private func end(_ outcome: SyncSetupFinish) {
        guard finish == nil else {
            let first = String(describing: finish)
            Self.logger.debug("⟦setup⟧ end(\(String(describing: outcome))) ignored: already finished, \(first)")
            return
        }
        finish = outcome
    }

    private func continueWithSync() async {
        guard let held = heldAccount else {
            Self.logger.debug("⟦setup⟧ continueWithSync: no held account, opening the create form")
            step = .account(.createForSync)
            return
        }
        await working { await handle(await services.sendHeldProof(held), intent: .createForSync) }
    }

    /// Routes by the remembered plan, not by the form: "Sign in" from a plan's account step keeps that plan.
    private func handle(_ outcome: AccountSignInOutcome, intent: AccountIntent) async {
        switch outcome {
        case .refused(let message), .failed(let message):
            Self.logger.error("⟦setup⟧ sign-in did not complete: \(message)")
            errorMessage = message
        case .needsUnlockOrPro(let account):
            heldAccount = account
            switch plan {
            case .pro: await buyPro(account)
            case .ultra: await continueToUltra(account)
            case nil: step = .yourPods(.needsUnlockOrPro)
            }
        case .ready(let account):
            heldAccount = account
            switch plan {
            case .pro where !account.isPro: await buyPro(account)
            case .ultra: await continueToUltra(account)
            case .pro, nil: await connect(account, offerPro: plan == nil && intent == .signIn && !account.isPro)
            }
        }
    }

    /// The held account's Ultra route: connect, buy, or stay held on the card with the line on Ultra's tier. When
    /// Ultra cannot be had here nothing connects, so the library moves only once the listener picks another plan. While the yearly plan
    /// is offered, Buy stays held on the card and asks which plan (`ultraPlanChoice`); the pick buys (`buyUltra(plan:)`).
    private func continueToUltra(_ account: AccountSession) async {
        switch await services.ultraRoute(for: account) {
        case .connect:
            await connect(account, offerPro: false)
        case .buy:
            await buyUltra(account, plan: .monthly)
        case .choosePlan(let choice):
            Self.logger.info("⟦setup⟧ Ultra with the yearly plan offered: asking which plan before buying")
            step = .yourPods(account.isUnlocked ? nil : .needsUnlockOrPro)
            ultraPlanChoice = choice
        case .unavailable(let notice):
            let reason = String(describing: notice)
            Self.logger.info("⟦setup⟧ Ultra unavailable for the held account (\(reason, privacy: .public)): nothing connects")
            step = .yourPods(account.isUnlocked ? nil : .needsUnlockOrPro)
            ultraNotice = notice
        }
    }

    /// Every outcome but a purchase lands on the card with the account held, where Ultra, Start with Sync and Pro stay
    /// available, as a cancelled Pro purchase does. Under Ask to Buy, Ultra and Pro wait for the approval; Start with Sync stays.
    private func buyUltra(_ account: AccountSession, plan: UltraPlan) async {
        switch await services.buyUltra(account, plan: plan) {
        case .purchased(let upgraded):
            heldAccount = upgraded
            await connect(upgraded, offerPro: false)
        case .pending:
            Self.logger.info("⟦setup⟧ the Ultra purchase waits for approval: the account stays held")
            step = .yourPods(account.isUnlocked ? nil : .needsUnlockOrPro)
            ultraNotice = .waitingForApproval
        case .cancelled:
            step = .yourPods(account.isUnlocked ? nil : .needsUnlockOrPro)
        case .failed(let message):
            Self.logger.error("⟦setup⟧ the Ultra purchase failed: \(message)")
            step = .yourPods(account.isUnlocked ? nil : .needsUnlockOrPro)
            errorMessage = message
        }
    }

    private func buyPro(_ account: AccountSession) async {
        switch await services.buyPro(account) {
        case .purchased(let upgraded):
            heldAccount = upgraded
            await connect(upgraded, offerPro: false, offersUltraChoice: false)
        case .notSold:
            // Nothing was bought, so Pro is not remembered: Start with Sync afterwards never buys.
            Self.logger.info("⟦setup⟧ Pro not sold to this account in this build")
            plan = nil
            step = .yourPods(account.isUnlocked ? nil : .needsUnlockOrPro)
            errorMessage = String(localized: ProSheetCopy.notSoldInThisBuild)
        case .cancelled:
            step = .yourPods(account.isUnlocked ? nil : .needsUnlockOrPro)
        case .failed(let message):
            Self.logger.error("⟦setup⟧ the Pro purchase failed: \(message)")
            step = .yourPods(account.isUnlocked ? nil : .needsUnlockOrPro)
            errorMessage = message
        }
    }

    /// - Parameter offersUltraChoice: false after a Pro purchase, which bought sync: the choice is only for Ultra.
    private func connect(_ account: AccountSession, offerPro: Bool, offersUltraChoice: Bool = true) async {
        // Ultra beside the listener's own sync: nothing is saved until they choose how to use it.
        if offersUltraChoice, let offer = services.ultraChoiceOffer(for: account) {
            Self.logger.info("⟦setup⟧ the account has Ultra beside the listener's own sync: asking how to use it, nothing connected")
            step = .ultraChoice(offer)
            return
        }
        do {
            try await services.connectAccount(account, target: target)
            heldAccount = nil
            // The plan was for this account. A failed local completion leaves the flow open, and must not reuse it.
            plan = nil
            if offerPro, entry == .onboarding, services.proPurchaseAvailable {
                step = .proOffer
            } else {
                end(.connected)
            }
        } catch {
            Self.logger.error("⟦setup⟧ connecting the account failed: \(error.localizedDescription)")
            // The account stays held and the listener lands on the card, where Start with Sync and Pro both retry.
            // Step first, message second, so the message belongs to the screen the listener is on.
            step = .yourPods(nil)
            errorMessage = error.localizedDescription
        }
    }

    /// "Keep" (and Not Now where leaving keeps): the account is saved for Ultra only, the listener's sync is left as it is.
    private func keepForUltraOnly(_ account: AccountSession, acknowledgedSyncUnlock: Bool) async {
        do {
            try await services.connectAccount(account, target: .ultraOnly(acknowledgedSyncUnlock: acknowledgedSyncUnlock))
            heldAccount = nil
            plan = nil
            end(.ultraOnly)
        } catch UltraModeCoordinator.Failure.needsSyncUnlockAcknowledged {
            // The Sync Unlock went away while the choice was up: the offer is asked again, so the warning shows and is what the
            // listener reads, and the next Continue acknowledges it.
            Self.logger.info("⟦setup⟧ keep refused until the Sync Unlock warning is on screen: asking the offer again")
            if let fresh = services.ultraChoiceOffer(for: account) {
                step = .ultraChoice(fresh)
            } else {
                errorMessage = Self.choiceLine(for: UltraModeCoordinator.Failure.needsSyncUnlockAcknowledged, moving: false)
            }
        } catch {
            Self.logger.error("⟦setup⟧ keeping the listener's sync for Ultra failed: \(error.localizedDescription)")
            if (error as? SyncSetupConnectorError) == .signInAgain { return await signInAgainFromTheChoice(error) }
            errorMessage = Self.choiceLine(for: error, moving: false)
        }
    }

    /// "Move": the offer's Vault profile is promoted, or the active library moves into the YourPods profile (adds only).
    private func moveLibrary(_ account: AccountSession, offer: UltraChoiceOffer) async {
        let target: ConnectTarget = if case .promoteVault(let vaultID) = offer.move { .promote(vaultProfileID: vaultID) } else { .moveLibrary }
        do {
            try await services.connectAccount(account, target: target)
            heldAccount = nil
            plan = nil
            // The library moved, whatever the merge question was answered before the choice: the confirmation says so.
            placement = .merge
            if target == .moveLibrary, case .server(let host) = offer.currentSync {
                step = .movedNotice(host: host)
            } else {
                end(.connected)
            }
        } catch {
            Self.logger.error("⟦setup⟧ moving the library to YourPods failed: \(error.localizedDescription)")
            if (error as? SyncSetupConnectorError) == .signInAgain { return await signInAgainFromTheChoice(error) }
            // A promote that failed after it converted and activated the Vault profile: the listener has moved, so the connector
            // offers no choice any more. Keep can no longer be honoured, so only Move (Try Again, the same promote) and Not Now remain,
            // and the line is the promotion error's own: "nothing was changed" would be untrue.
            if case .promote = target, services.ultraChoiceOffer(for: account) == nil {
                Self.logger.info("⟦setup⟧ the Vault profile was converted before its upload failed: only Move and Not Now remain")
                step = .ultraChoice(offer.movingOnly)
                errorMessage = error.localizedDescription
                return
            }
            errorMessage = Self.choiceLine(for: error, moving: true)
        }
    }

    /// The connector no longer holds the account (or its session is not this account's), so neither choice can succeed, and with the
    /// Sync Unlock warning there is no Not Now to leave by. The held account is discarded as Back and Not Now
    /// discard it, and the sign-in form opens with the line. The mode is never set here. The purchase stays with the account, and
    /// the remembered plan routes the next sign-in back to the choice.
    private func signInAgainFromTheChoice(_ error: any Error) async {
        Self.logger.info("⟦setup⟧ the Ultra choice needs a new sign-in: the account is discarded, nothing is set")
        await dropHeldAccount()
        step = .account(.signIn)
        errorMessage = error.localizedDescription
    }

    /// The line a failed choice shows. Another screen's mode change still running (`busy`) and a choice no longer offered
    /// (`notNeeded`) are not the listener's doing and show nothing; their description reads as the move-failed sentence. A refused
    /// Sync Unlock proof says why. Otherwise a move shows the move-failed sentence, a keep its error's own line.
    private static func choiceLine(for error: any Error, moving: Bool) -> String? {
        if let failure = error as? UltraModeCoordinator.Failure, failure == .busy || failure == .notNeeded {
            logger.info("⟦setup⟧ the Ultra choice's call was not made (busy, or no longer offered): no line")
            return nil
        }
        if case .proofRefused(let message) = error as? SyncSetupConnectorError { return message }
        return moving ? String(localized: UltraChoiceCopy.moveFailed) : error.localizedDescription
    }

    private func dropHeldAccount() async {
        // The line and the plan question belong to the held account, so they go with it.
        ultraNotice = nil
        ultraPlanChoice = nil
        guard heldAccount != nil else {
            Self.logger.debug("⟦setup⟧ dropHeldAccount: no account held")
            return
        }
        Self.logger.info("⟦setup⟧ dropping the held account")
        heldAccount = nil
        await services.discardHeldAccount()
    }
}

private extension UltraChoiceOffer {
    /// The same offer with only "Move": after a Vault was converted by a promote whose upload failed. Not Now then drops the held
    /// account (the connector keeps it signed in, as the converted profile uses it) instead of keeping.
    var movingOnly: UltraChoiceOffer {
        UltraChoiceOffer(email: email, currentSync: currentSync, move: move, keepAllowed: false, keepNeedsSyncUnlock: false,
                         moveIsSwitchBack: moveIsSwitchBack, preselected: .move, dismissalKeeps: false)
    }
}
