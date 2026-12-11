import os
import SwiftUI

/// Copy of the Pro sheet and its Settings row that the sync-choice screens do not share.
enum ProSheetCopy {
    static let adsNote = LocalizedStringResource("proSheet.adsNote",
        defaultValue: "Please note: ads inside episodes are part of the episode. Pro does not remove them.",
        comment: "Note on the Pro sheet. Some podcasts put ads into the episode audio itself; Pro does not change that. Do not suggest any feature blocks or removes ads.")
    static let needsAccount = LocalizedStringResource("proSheet.needsAccount",
        defaultValue: "Pro needs a YourPods account.",
        comment: "Above the Pro button for a listener with no YourPods account: the button first takes them to create one or sign in. 'Pro' and 'YourPods' are product names and are not translated.")
    static let switchAccount = LocalizedStringResource("proSheet.switchAccount",
        defaultValue: "To subscribe, switch to your YourPods account in Manage Profiles.",
        comment: "Above the disabled Pro button when a YourPods account is already saved on this device but another profile is active. This is BUYING A SUBSCRIPTION, not subscribing to a podcast. 'Manage Profiles' is the existing Settings button; use its translation exactly. The text also shows on the Mac, so keep the wording free of touch-only verbs.")
    static func justWantSync(price: String?) -> LocalizedStringResource {
        guard let price else {
            return LocalizedStringResource("proSheet.justWantSync", defaultValue: "Just want sync? Get the Sync Unlock",
                comment: "Link on the Pro sheet for a listener who only wants syncing: it opens the one-time Sync Unlock purchase. 'Sync Unlock' is the purchase's name; use the glossary form the app already uses for it (de Sync-Freischaltung, es desbloqueo de sincronización, fr déblocage de la synchronisation, it sblocco della sincronizzazione, nl syncontgrendeling).")
        }
        return LocalizedStringResource("proSheet.justWantSync.price", defaultValue: "Just want sync? Sync Unlock, \(price) once",
            comment: "Link on the Pro sheet for a listener who only wants syncing. Argument 1 is the App Store's already-localized price, e.g. '$X.XX'; it is a one-time purchase. 'Sync Unlock' is the purchase's name; use the glossary form the app already uses for it (de Sync-Freischaltung, es desbloqueo de sincronización, fr déblocage de la synchronisation, it sblocco della sincronizzazione, nl syncontgrendeling).")
    }
    /// In place of the Subscribe button on the sheet and the card, in a build that sells no Pro
    /// (`EntitlementStore.proPurchaseAvailable`).
    static let notSoldInThisBuild = LocalizedStringResource("proSheet.notSoldInThisBuild",
        defaultValue: "Pro can't be bought in this build.",
        comment: "Shown on the Pro sheet and the Pro card in place of the Subscribe button, in test builds where Pro cannot be bought. 'Pro' is a product name and is not translated. 'Build' means this version of the app; use the term the app's About screen uses (de Build, es compilación, fr build, it build, nl build).")
    /// The Pro card's name on the plan screen, beside "YourPods Ultra": the existing "YourPods Pro" entry, which the
    /// Settings row and the Mac sheet's heading already use. The comment is that entry's own.
    static let proCardName = LocalizedStringResource("YourPods Pro",
        comment: "Product name of the paid tier: the title of the Settings suggestion row, its VoiceOver label, and the main heading of the paywall. Never translated.")
    static let rowLine = LocalizedStringResource("proSheet.rowLine",
        defaultValue: "No ads in the app, ever. Pro adds more and supports development.",
        comment: "Line under 'YourPods Pro' in Settings. 'No ads in the app' means the app itself shows none; it does not claim to remove ads inside episodes.")

    /// The line above the Pro button. Nothing with an active YourPods account. With none, Pro
    /// needs one. With one saved but another profile active, the way to it: Add Account offers no second YourPods account,
    /// so the account step would be a dead end. In the Ultra-only mode that saved account is inactive by design and Manage Profiles
    /// would start the move, so the line says why Pro waits and that the move is in Settings (the mode wins over `hasSavedAccount`,
    /// which the two presenters of the plan screen do not both pass).
    static func accountLine(hasActiveAccount: Bool, hasSavedAccount: Bool, ultraOnly: Bool) -> LocalizedStringResource? {
        if hasActiveAccount { return nil }
        if ultraOnly { return UltraChoiceCopy.proNeedsLibrary }
        return hasSavedAccount ? switchAccount : needsAccount
    }

    /// The Subscribe button's VoiceOver hint. While the button waits for a saved YourPods account that is not active, the
    /// way to it: a rotor user would otherwise hear only "dimmed". Empty otherwise, and VoiceOver skips an empty hint.
    /// In the Ultra-only mode the button waits for the move, and the hint says so (`accountLine`'s answer for the mode).
    /// Every non-empty answer is one `String(localized:)` of an existing catalog key.
    static func subscribeHint(hasActiveAccount: Bool, hasSavedAccount: Bool, ultraOnly: Bool) -> String {
        guard !hasActiveAccount else { return "" }
        if ultraOnly { return String(localized: UltraChoiceCopy.proNeedsLibrary) }
        guard hasSavedAccount else { return "" }
        return String(localized: switchAccount)
    }
}

/// The plan screen. Settings' plan row and the onboarding Pro offer present it, and inject the
/// managers it reads. It shows both plans when available. Pricing comes from StoreKit before sign-in and RevenueCat after,
/// and StoreKit supplies trial eligibility.
struct ProPaywallView: View {
    @Environment(SubscriptionManager.self) private var subscriptionManager
    @Environment(EntitlementStore.self) private var entitlements
    @Environment(SettingsManager.self) private var settings
    @Environment(\.dismiss) private var dismiss
    /// The one Ultra offer, read as an optional: a sheet that hands none over shows an active account no Ultra card.
    @Environment(UltraOfferModel.self) private var ultraOfferModel: UltraOfferModel?

    /// "Not Now" in the onboarding Pro offer. Nil elsewhere.
    var onSkip: (() -> Void)?
    /// "Don't show this again", from the Settings row. Shown only while hiding is allowed.
    var onDoNotAskAgain: (() -> Void)?
    /// With no YourPods account, Pro's button and Get Ultra call this with their plan, to open the YourPods account step
    /// with that plan remembered. Nil where there is no such step to open; the buttons
    /// then wait.
    var onNeedsAccount: ((SetupPlan) -> Void)?
    /// A YourPods profile is saved on this device but another one is active: the sheet says how to switch
    /// to it instead of offering the account step.
    var yourPodsAccountSaved = false
    /// What "Set Up Ultra" does, for a listener with a saved, inactive YourPods account when `offersChoice` is on. Nil where nothing
    /// opens the choice: the card then draws no button for it.
    var onChooseHowToUse: (() -> Void)? = nil
    /// Whether the choice of how to use a saved YourPods account with Ultra can be offered from this sheet. Off by default, so every
    /// presenter behaves as it always has until it opts in.
    var offersChoice = false
    /// What "Sign in again to use Ultra" does on the Ultra card while the Ultra-only account's session is gone. Nil where nothing opens
    /// the form: the card then draws the line alone. The plan row (`ProNudgeRow`) hands one over.
    var onSignInAgain: (() -> Void)? = nil

    private static let logger = Logger(subsystem: "com.yourpods", category: "sync-setup")

    @State private var cardOffer: ProCardOffer?
    @State private var accountTrial: ProductIntroOffer?
    @State private var syncPrice: String?
    @State private var showUnlock = false
    @State private var errorMessage: String?
    @State private var isRestoring = false
    @State private var restoreNote: LocalizedStringResource?
    /// Ultra's StoreKit price, which a listener with no account is shown (RevenueCat does not run
    /// before a sign-in).
    @State private var ultraCardPrice: String?
    /// The active account's Ultra offer has loaded, so a `.nothing` answer means "not yet" rather than "still loading".
    @State private var ultraOfferLoaded = false
    /// The feature icons are `.title3`, so their column grows with them and is shared by every row: a literal width let a
    /// large icon overflow into the title at the largest Dynamic Type size, and one width keeps the titles aligned.
    @ScaledMetric(relativeTo: .title3) private var featureIconWidth: CGFloat = 28

    /// A YourPods account is the active profile: RevenueCat prices and sells Pro for it. The same test as
    /// `EntitlementStore.activeAccount`: a profile with no server is never an account, whatever its type says.
    private var hasYourPodsAccount: Bool {
        guard let active = settings.activeProfile else { return false }
        return active.profileType == .yourpodsPro && !active.isLocal
    }
    /// The Ultra-only mode is in effect: a saved, inactive YourPods account serves Ultra beside the listener's own sync. The same answer
    /// the Ultra offer model's account rule reaches through the resolver (`ultraOnlyAccount` is wired to it).
    private var ultraOnly: Bool { entitlements.ultraOnlyAccount() != nil }
    /// An Ultra account exists for this screen: the active profile is a YourPods account, or the Ultra-only mode is in effect. Pro still
    /// follows `hasYourPodsAccount` alone: nothing of Pro works without a YourPods sync profile.
    private var hasUltraAccount: Bool { hasYourPodsAccount || ultraOnly }
    private var price: String? { hasYourPodsAccount ? subscriptionManager.localizedPrice : cardOffer?.price }
    private var trial: ProductIntroOffer? { hasYourPodsAccount ? accountTrial : cardOffer?.trial }

    /// Who Restore Purchases restores for.
    enum RestoreRoute: Equatable {
        /// The active YourPods account: RevenueCat restores Pro or Ultra.
        case account
        /// The Ultra-only account: Ultra through the one offer model, and the Sync Unlock from the App Store. RevenueCat's
        /// Pro restore follows the active profile, a gPodder or Vault one in the mode, so it is never asked.
        case ultraOnlyAccount
        /// No account: the Sync Unlock, and a note that a subscription is restored by signing in.
        case noAccount
    }

    /// Whether the Pro card shows Subscribe. A TestFlight build, which runs on iPhone and iPad, sells Pro only to an
    /// account the server allows (`appStoreSandboxProOk`): the card hides Subscribe only once the server has said
    /// no, and the tap asks again (`subscribe()`), so a slow or failed fetch never shows an allowed account "can't be bought". With no
    /// account Subscribe opens the account step, whose purchase asks the server first (`SyncSetupConnector.buyPro`).
    nonisolated static func showsSubscribe(proPurchaseAvailable: Bool, hasAccount: Bool, sandboxProOk: Bool?) -> Bool {
        proPurchaseAvailable || !hasAccount || sandboxProOk != false
    }

    /// An Ultra-only account can restore Ultra once the build channel is known.
    nonisolated static func restoreRoute(hasYourPodsAccount: Bool, ultraOnly: Bool, offersUltra: Bool) -> RestoreRoute {
        if hasYourPodsAccount { return .account }
        return ultraOnly && offersUltra ? .ultraOnlyAccount : .noAccount
    }

    /// What the plan screen does when the account's Ultra offer changes.
    enum UltraChange: Equatable { case stay, close, announceAndClose }

    /// What the plan screen does when the account's Ultra offer goes from `old` to `new`. The server's confirmation of a purchase usually
    /// turns confirming into nothing first (the session says Ultra before the plan's reload lands), so that change is read by the Ultra
    /// offer sheet's own rule (`UltraOfferSheet.announcesUltraIsOn`): the screen says "YourPods Ultra is on." and closes, rather than
    /// showing "not yet" after a paid purchase. A plan closes it too. A plain nothing is a valid "not yet" card, and an account switch
    /// out of confirming makes the same change with Ultra off: both keep it open.
    nonisolated static func ultraChange(from old: UltraOfferState?, to new: UltraOfferState?, ultraIsOn: Bool) -> UltraChange {
        if UltraOfferSheet.announcesUltraIsOn(from: old, to: new, ultraIsOn: ultraIsOn) { return .announceAndClose }
        if case .plan? = new { return .close }
        return .stay
    }

    /// Whether an Ultra purchase is pending on the plan screen: in flight, or being confirmed, or waiting for Ask to Buy. `isBuying`
    /// clears as soon as StoreKit returns, so the confirming card counts too: a listener who has just paid for Ultra never starts a Pro
    /// purchase in the same subscription group.
    nonisolated static func isUltraPurchasePending(isBuying: Bool, content: UltraPlanCardContent) -> Bool {
        if isBuying { return true }
        if case .confirming = content { return true }
        return false
    }

    /// Pro's button waits for any ongoing Ultra purchase or confirmation.
    private var ultraPurchasePending: Bool {
        Self.isUltraPurchasePending(isBuying: ultraOfferModel?.isBuying ?? false, content: ultraContent)
    }

    var body: some View {
        ScrollView {
            plans
        }
        #if os(macOS)
        .frame(minWidth: 480, minHeight: 560)
        #endif
        .task { await load() }
        // Beside the Pro prices, never behind the App Store check, so the Ultra card does not wait for it.
        .task { await loadUltraOffer() }
        // Ultra came on for the account: nothing is left to offer. A purchase confirmed from here is said, as the Ultra offer sheet
        // says it, before the screen closes.
        .onChange(of: ultraOfferModel?.state) { old, new in
            switch Self.ultraChange(from: old, to: new, ultraIsOn: ultraOfferModel?.ultraIsOn ?? false) {
            case .stay:
                Self.logger.debug("⟦setup⟧ Plan screen: the Ultra offer changed but Ultra is not on; staying open")
            case .close:
                Self.logger.info("⟦setup⟧ Plan screen: Ultra is on for the account; closing")
                dismiss()
            case .announceAndClose:
                Self.logger.info("⟦setup⟧ Plan screen: the server confirmed the Ultra purchase; announcing it and closing")
                AccessibilityNotification.Announcement(UltraOfferSheet.confirmedAnnouncement()).post()
                dismiss()
            }
        }
        // The offering can arrive after the sheet opens (RevenueCat finishes its identity transition first), so the
        // account's trial is looked up again when its product appears.
        .task(id: subscriptionManager.currentProductID) { await loadAccountTrial() }
        // Unlocked from here: a paused YourPods account unlocks on our server too. A Vault listener has no locked account,
        // and the call then returns nil.
        .syncUnlockSheet(isPresented: $showUnlock, entitlements: entitlements) {
            Task { _ = await entitlements.sendProofForLockedActiveAccount() }
        }
        .alert("Purchase Error", isPresented: Binding(get: { errorMessage != nil },
                                                      set: { if !$0 { errorMessage = nil } })) {
            Button("OK") {}
        } message: {
            Text(verbatim: errorMessage ?? "")
        }
    }

    // MARK: - Parts

    /// The plan screen: its title, the Pro card, the Ultra card where it draws, then the actions that
    /// serve both.
    private var plans: some View {
        VStack(spacing: 20) {
            Text(PlanChoiceCopy.title)
                .font(.largeTitle.bold())
                .multilineTextAlignment(.center)
                .accessibilityAddTraits(.isHeader)
            proCard
            ultraCard
            secondaryActions
        }
        .padding(.horizontal)
        .padding(.vertical, 24)
        .frame(maxWidth: 560)
        .frame(maxWidth: .infinity)
    }

    /// What the Pro sheet showed, as a card headed "YourPods Pro" beside "YourPods Ultra": the price line, the features, the
    /// ads note, then the purchase. A build that sells no Pro (TestFlight) says so in place of the purchase.
    private var proCard: some View {
        TierCard(name: ProSheetCopy.proCardName, price: SyncChoiceCopy.proTierPrice(price: price, trial: trial)) {
            features
            Text(ProSheetCopy.adsNote)
                .font(.footnote)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            if Self.showsSubscribe(proPurchaseAvailable: entitlements.proPurchaseAvailable, hasAccount: hasYourPodsAccount,
                                   sandboxProOk: ultraOfferModel?.activeAccountOffer?.appStoreSandboxProOk) {
                if !hasYourPodsAccount, cardOffer?.isEarlyAdopterPrice == true {
                    Text(SyncChoiceCopy.proEarlyAdopter)
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                if let line = ProSheetCopy.accountLine(hasActiveAccount: hasYourPodsAccount, hasSavedAccount: yourPodsAccountSaved,
                                                       ultraOnly: ultraOnly) {
                    Text(line)
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                subscribeButton
                Text("Cancel anytime · No contracts")
                    .font(.caption)
                    .foregroundStyle(.tertiary)
                    .frame(maxWidth: .infinity)
            } else {
                Text(ProSheetCopy.notSoldInThisBuild)
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .accessibilityElement(children: .contain)
    }

    /// Ultra's price: RevenueCat's once the account's offering has it, StoreKit's before that and before a sign-in.
    private var ultraPrice: String? { ultraOfferModel?.displayPrice ?? ultraCardPrice }

    /// A development or TestFlight build, as the offer model reads it; without a model, from the build channel.
    private var ultraIsSandboxBuild: Bool { ultraOfferModel?.isSandboxBuild ?? (entitlements.channel != .appStore) }

    /// What the Ultra card draws. A build must know its StoreKit environment before advertising Ultra.
    private var ultraContent: UltraPlanCardContent {
        UltraPlanCardPolicy.content(channel: entitlements.channel, price: ultraPrice,
                                    hasUltraAccount: hasUltraAccount, hasSavedAccount: yourPodsAccountSaved, offersChoice: offersChoice,
                                    state: ultraOfferModel?.state, offerLoaded: ultraOfferLoaded,
                                    isSandboxBuild: ultraIsSandboxBuild, needsSignIn: entitlements.ultraOnlyNeedsSignIn())
    }

    /// The Ultra card, where `UltraPlanCardPolicy` draws one. While the offer model offers the yearly plan the card shows the plan choice,
    /// opening on yearly every time the card appears: the model keeps one selection for every surface.
    @ViewBuilder private var ultraCard: some View {
        let content = ultraContent
        if content != .hidden, let ultraPrice {
            UltraPlanCard(content: content, price: ultraPrice, yearlyPrice: ultraOfferModel?.yearlyPrice,
                          selectedPlan: ultraOfferModel?.planToBuy ?? .monthly, isBuying: ultraOfferModel?.isBuying ?? false,
                          confirmingIsOverdue: ultraOfferModel?.confirmingIsOverdue ?? false,
                          isSandboxBuild: ultraIsSandboxBuild, message: ultraOfferModel?.message, onGetUltra: { Task { await getUltra() } },
                          onSelectPlan: { ultraOfferModel?.select($0) },
                          onChooseHowToUse: onChooseHowToUse, onSignInAgain: onSignInAgain)
                // One purchase at a time: Get Ultra waits while Pro is bought or purchases are restored.
                .disabled(subscriptionManager.isPurchasing || isRestoring)
                .onAppear { ultraOfferModel?.select(.yearly) }
        }
    }

    /// The feature list inside the Pro card.
    private var features: some View {
        VStack(alignment: .leading, spacing: 14) {
            ForEach(SyncChoiceCopy.proFeatures) { feature in
                HStack(alignment: .top, spacing: 12) {
                    Image(systemName: feature.symbol)
                        .font(.title3)
                        .foregroundStyle(.purple)
                        .frame(width: featureIconWidth)
                        .accessibilityHidden(true)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(feature.title).font(.subheadline.weight(.semibold))
                            .fixedSize(horizontal: false, vertical: true)
                        Text(feature.line).font(.subheadline).foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                .accessibilityElement(children: .combine)
            }
        }
    }


    private var subscribeButton: some View {
        Button { Task { await subscribe() } } label: {
            HStack {
                Text(SyncChoiceCopy.proButton(price: price, trial: trial)).font(.headline)
                if subscriptionManager.isPurchasing {
                    // The button is disabled while buying and says what it is; the spinner adds nothing to speak.
                    ProgressView().controlSize(.small).tint(.white).accessibilityHidden(true)
                }
            }
            .frame(maxWidth: .infinity)
            .padding()
            .background(Color.purple)
            .foregroundStyle(.white)
            .clipShape(RoundedRectangle(cornerRadius: 14))
        }
        .disabled(subscriptionManager.isPurchasing || isRestoring || ultraPurchasePending
                  || (!hasYourPodsAccount && onNeedsAccount == nil))
        .accessibilityHint(ProSheetCopy.subscribeHint(hasActiveAccount: hasYourPodsAccount,
                                                      hasSavedAccount: yourPodsAccountSaved, ultraOnly: ultraOnly))
    }

    private var secondaryActions: some View {
        VStack(spacing: 10) {
            if !entitlements.syncUnlocked {
                Button { showUnlock = true } label: {
                    Text(ProSheetCopy.justWantSync(price: syncPrice)).font(.footnote)
                }
            }
            Button { Task { await restore() } } label: {
                HStack(spacing: 4) {
                    Text("Restore Purchases")
                    if isRestoring { ProgressView().controlSize(.mini).accessibilityHidden(true) }
                }
                .font(.caption)
            }
            .disabled(subscriptionManager.isPurchasing || isRestoring)
            if let restoreNote {
                Text(restoreNote)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .padding(.horizontal)
            }
            HStack(spacing: 4) {
                Link("Terms", destination: AppURLs.termsOfService)
                Text(verbatim: "·").foregroundStyle(.tertiary)
                Link("Privacy", destination: AppURLs.privacyPolicy)
            }
            .font(.caption2)
            if let onSkip {
                Button("Not Now", action: onSkip)
                    .font(.headline)
                    .padding(.top, 4)
            }
            if let onDoNotAskAgain,
               SettingsAccountHeader.canHideProNudge(isPro: subscriptionManager.isPro, syncUnlocked: entitlements.syncUnlocked) {
                Button(action: onDoNotAskAgain) {
                    Text("Don't show this again")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                .accessibilityHint(String(localized: entitlements.channel == .unknown
                    ? "Hides the YourPods Pro upgrade row in Settings"
                    : PlanChoiceCopy.doNotShowHint))
            }
        }
    }

    // MARK: - Actions

    private func load() async {
        // A listener with sync locked who opens the sheet gets the App Store check, so a pre-free buyer sees
        // sync included and may hide the row. TestFlight and Xcode builds skip it.
        if !entitlements.syncUnlocked {
            await entitlements.checkAppStorePurchaseInStoreBuild()
        }
        if !entitlements.syncUnlocked { syncPrice = await entitlements.syncUnlockPrice() }
        // With an account the price is RevenueCat's and the trial follows its product (`loadAccountTrial`).
        if !hasYourPodsAccount { cardOffer = await entitlements.proCardOffer() }
    }

    private func loadAccountTrial() async {
        guard hasYourPodsAccount, let productID = subscriptionManager.currentProductID else {
            accountTrial = nil
            return
        }
        let trial = await entitlements.proTrial(productID: productID)
        // `.task(id:)` cancels this when the product changes or the sheet goes: an answer for the old product must not
        // overwrite the newer one.
        guard !Task.isCancelled else {
            Self.logger.debug("⟦setup⟧ Pro sheet: the trial lookup for \(productID, privacy: .public) was cancelled; dropping its answer")
            return
        }
        accountTrial = trial
    }

    /// Ultra's StoreKit price, then the offer for the active or Ultra-only account.
    /// `settingsAppeared()` fetches at most once a minute.
    private func loadUltraOffer() async {
        ultraCardPrice = await entitlements.ultraCardPrice()
        guard hasUltraAccount else {
            Self.logger.debug("⟦setup⟧ Plan screen: no Ultra account, so no Ultra offer to load; Get Ultra opens the account step")
            return
        }
        guard let ultraOfferModel else {
            Self.logger.info("⟦setup⟧ Plan screen: no Ultra offer model was handed to the sheet; the account's Ultra card stays hidden")
            return
        }
        await ultraOfferModel.settingsAppeared()
        ultraOfferLoaded = true
    }

    /// Get Ultra. With no Ultra account, the account step with Ultra remembered; with one (the active YourPods
    /// profile, or the Ultra-only account), the account's purchase through the one offer model, which buys for the resolver's account and
    /// only while that account's offer is Buy.
    private func getUltra() async {
        guard hasUltraAccount else {
            if let onNeedsAccount {
                Self.logger.info("⟦setup⟧ Plan screen: no Ultra account, handing Ultra over to the account step")
                onNeedsAccount(.ultra)
            } else {
                Self.logger.info("⟦setup⟧ Plan screen: no Ultra account and no account step to open for Ultra")
            }
            return
        }
        guard let ultraOfferModel else {
            Self.logger.error("⟦setup⟧ Plan screen: Get Ultra for an account, but no Ultra offer model was handed to the sheet")
            return
        }
        await ultraOfferModel.buy()
    }

    private func subscribe() async {
        guard hasYourPodsAccount else {
            if let onNeedsAccount {
                Self.logger.info("⟦setup⟧ Pro sheet: no YourPods account, handing over to the account step")
                onNeedsAccount(.pro)
            } else {
                Self.logger.info("⟦setup⟧ Pro sheet: no YourPods account and no account step to open")
            }
            return
        }
        // A sandbox build asks the server at the tap, past any cached answer: only an account it allows buys Pro.
        if !entitlements.proPurchaseAvailable {
            guard let ultraOfferModel, await ultraOfferModel.freshSandboxProAnswer() else {
                Self.logger.info("⟦setup⟧ Pro sheet: this sandbox build may not sell Pro to this account; nothing bought")
                errorMessage = String(localized: ProSheetCopy.notSoldInThisBuild)
                return
            }
        }
        do {
            try await subscriptionManager.purchasePro()
            guard subscriptionManager.isPro else {
                Self.logger.info("⟦setup⟧ Pro sheet: the purchase was not completed")
                return
            }
            // RevenueCat raised the verdict, so a paused pending account resumes now, and a
            // pending answer while the webhook is on its way pauses nothing (`EntitlementStore.proPurchaseWindow`).
            // Under the Ultra-only account when that mode is in effect (it is nil otherwise), else the active profile's login.
            if let account = entitlements.ultraOnlyAccount() ?? settings.activeProfile?.username {
                entitlements.recordPurchasedPro(account: account)
            } else {
                Self.logger.error("⟦setup⟧ Pro sheet: bought Pro but the active profile has no account name to record it for")
            }
            dismiss()
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    /// Restore the account's subscription and, in Ultra-only mode, the Sync Unlock as well.
    private func restore() async {
        isRestoring = true
        defer { isRestoring = false }
        restoreNote = nil
        let offersUltra = entitlements.channel != .unknown
        switch Self.restoreRoute(hasYourPodsAccount: hasYourPodsAccount, ultraOnly: ultraOnly, offersUltra: offersUltra) {
        case .ultraOnlyAccount:
            if ultraOfferModel == nil {
                Self.logger.info("⟦setup⟧ Plan screen: Restore in the Ultra-only mode, but no Ultra offer model was handed to the sheet")
            }
            await ultraOfferModel?.restore()
            _ = await entitlements.restorePurchases()
            return
        case .noAccount:
            _ = await entitlements.restorePurchases()
            restoreNote = PlanChoiceCopy.restoreBySigningIn
            return
        case .account:
            break
        }
        do {
            try await subscriptionManager.restorePurchases()
            if subscriptionManager.isPro { dismiss() }
        } catch {
            errorMessage = error.localizedDescription
        }
    }
}
