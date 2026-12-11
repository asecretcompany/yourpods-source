import os
import SwiftUI

/// The plan row in Settings: every listener without Pro sees it until they hide it. It
/// opens the plan chooser. With no YourPods account, the chooser opens account setup for the selected plan.
struct ProNudgeRow: View {
    @Environment(SubscriptionManager.self) private var subscriptionManager
    @Environment(SettingsManager.self) private var settings
    @Environment(EntitlementStore.self) private var entitlements
    @Environment(PodcastManager.self) private var podcastManager
    @Environment(PlayerManager.self) private var playerManager
    @Environment(DownloadManager.self) private var downloadManager
    /// Read as an optional and handed to the plan screen for its Ultra card: a Mac sheet inherits no environment.
    @Environment(UltraOfferModel.self) private var ultraOfferModel: UltraOfferModel?
    @State private var showPaywall = false
    @State private var openAccountAfterPaywall = false
    @State private var showAccountSetup = false
    /// The plan chosen on the plan screen with no YourPods account, which the account step opens for.
    @State private var pendingPlan: SetupPlan?
    /// "Set Up Ultra" on the plan screen: the saved YourPods profile whose Ultra choice opens once the plan screen has gone.
    @State private var choiceAfterPaywall: String?
    /// "Sign in again to use Ultra" on the plan screen: the sign-in form opens once the plan screen has gone.
    @State private var signInAfterPaywall = false
    /// The Ultra choice or the sign-in form, one sheet at a time after the plan screen.
    @State private var modeSheet: ModeSheet?
    /// The profile the open choice is for, until its sheet has gone: whether the plan screen comes back is decided then.
    @State private var choiceOpenFor: String?
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    private static let logger = Logger(subsystem: "com.yourpods", category: "sync-setup")

    /// What opens after the plan screen for an Ultra account that is saved but not the sync.
    private enum ModeSheet: Identifiable {
        case choice(profileID: String)
        case signIn(UltraSignInAgainModel)

        var id: String {
            switch self {
            case .choice(let profileID): "choice-\(profileID)"
            case .signIn(let model): "signIn-\(ObjectIdentifier(model).hashValue)"
            }
        }
    }

    private var offersUltra: Bool { entitlements.channel != .unknown }


    /// At accessibility sizes the icon sits above the text instead of beside it: in a row the text column was about 196
    /// points and words broke mid-word. The layout is the only thing that changes (as in `SyncChoiceButton`).
    private var stacksVertically: Bool { dynamicTypeSize.isAccessibilitySize }

    private var layout: AnyLayout {
        stacksVertically ? AnyLayout(VStackLayout(alignment: .leading, spacing: 8))
                         : AnyLayout(HStackLayout(alignment: .center, spacing: 12))
    }

    /// Pro listeners see the tier badge in the account header instead, and hiding every plan the row offers hides it
    /// (`PlanRowPolicy`). But never out from under its own sheets: `isPro` flips mid-flow (a Pro purchase sets `rcIsPro`;
    /// signing in to a Pro account sets `serverIsPro`), and removing the row would tear down the sheet that hosts the flow,
    /// with the purchase window, the held first sync and the error line.
    private var showsRow: Bool {
        PlanRowPolicy.showsRow(isPro: subscriptionManager.isPro, proDismissed: settings.proNudgeDismissed,
                               ultraDismissed: settings.ultraOfferDismissed, offersUltra: offersUltra)
            || showPaywall || openAccountAfterPaywall || showAccountSetup
            || choiceAfterPaywall != nil || signInAfterPaywall || modeSheet != nil || choiceOpenFor != nil
    }

    private var title: LocalizedStringResource {
        offersUltra ? PlanChoiceCopy.rowTitle : ProSheetCopy.proCardName
    }

    var body: some View {
        // Read here, not only inside the account sheet's closure: a sheet's content comes from the last `body`, and a state
        // that `body` never reads does not refresh it, so the account step could open for the plan from before the tap.
        let accountStep = SyncSetupStep.account(pendingPlan == .ultra ? .createForUltra : .createForPro)
        // Read the saved profile here so the presented sheet sees the current choice.
        let choiceProfileID = playerManager.ultraMode?.choiceProfileID

        if showsRow {
            Section {
                // Both sheets hang on the Button, not on the Section: presentation modifiers on a Section inside a Form
                // are unreliable.
                Button {
                    showPaywall = true
                } label: {
                    layout {
                        Image(systemName: "star.circle.fill")
                            .font(.title2)
                            .foregroundStyle(.purple)
                            .accessibilityHidden(true)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(title)
                                .font(.subheadline.weight(.semibold))
                                .foregroundStyle(.primary)
                                .fixedSize(horizontal: false, vertical: true)
                            Text(ProSheetCopy.rowLine)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                        // The chevron has no room to be useful in the stacked layout, and the whole row is the button.
                        if !stacksVertically {
                            Spacer()
                            Image(systemName: "chevron.right")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .accessibilityHidden(true)
                        }
                    }
                }
                // `.plain` stops the list-row Button from tinting the whole label with the accent colour.
                .buttonStyle(.plain)
                .contentShape(Rectangle())
                .accessibilityLabel(String(localized: title))
                .accessibilityHint(String(localized: offersUltra ? PlanChoiceCopy.rowHint
                                                                  : "Support development and unlock extra features"))
                .sheet(isPresented: $showPaywall, onDismiss: openAfterPlanScreen) {
                    let hasYourPodsProfile = Self.hasSavedYourPodsProfile(in: ServerProfile.loadSaved())
                    NavigationStack {
                        ProPaywallView(onDoNotAskAgain: {
                            settings.proNudgeDismissed = true
                            if offersUltra { settings.ultraOfferDismissed = true }
                            showPaywall = false
                        }, onNeedsAccount: hasYourPodsProfile ? nil : { plan in
                            pendingPlan = plan
                            openAccountAfterPaywall = true
                            showPaywall = false
                        }, yourPodsAccountSaved: hasYourPodsProfile, onChooseHowToUse: chooseAction(for: choiceProfileID),
                        offersChoice: choiceProfileID != nil, onSignInAgain: openSignInAfterPlanScreen)
                        .toolbar {
                            ToolbarItem(placement: .cancellationAction) {
                                AdaptiveToolbarButton("Done", systemImage: "xmark", semantic: .close) { showPaywall = false }
                            }
                        }
                    }
                    // A Mac sheet inherits no environment (MacSheetEnvironmentSweepTests).
                    .environment(subscriptionManager)
                    .environment(entitlements)
                    .environment(settings)
                    .environment(ultraOfferModel)
                }
                .sheet(isPresented: $showAccountSetup) {
                    // Account setup opens for the chosen plan. Dismissing the sheet ends the flow without calling `onFinish`.
                    SyncSetupView(entry: accountEntry, startAt: accountStep) { finish in
                        showAccountSetup = false
                    }
                    .environment(settings)
                    .environment(podcastManager)
                    .environment(playerManager)
                    .environment(downloadManager)
                    .environment(subscriptionManager)
                    .environment(entitlements)
                }
                .sheet(item: $modeSheet, onDismiss: afterModeSheet) { item in
                    Group {
                        switch item {
                        case .choice(let profileID):
                            UltraModeSheet(profileID: profileID) { modeSheet = nil }
                        case .signIn(let model):
                            UltraSignInAgainSheet(model: model) { modeSheet = nil }
                        }
                    }
                    // The same managers the row's other sheets get: a Mac sheet inherits no environment.
                    .environment(settings)
                    .environment(podcastManager)
                    .environment(playerManager)
                    .environment(downloadManager)
                    .environment(subscriptionManager)
                    .environment(entitlements)
                    .environment(ultraOfferModel)
                }
            }
        }
    }

    /// "Set Up Ultra": closes the plan screen; its `onDismiss` opens the choice. Nil without a profile to choose for: the card then draws
    /// no button.
    private func chooseAction(for profileID: String?) -> (() -> Void)? {
        guard let profileID else { return nil }
        return {
            choiceAfterPaywall = profileID
            showPaywall = false
        }
    }

    /// "Sign in again to use Ultra" on the plan card: closes the plan screen; its `onDismiss` opens the sign-in form.
    private func openSignInAfterPlanScreen() {
        signInAfterPaywall = true
        showPaywall = false
    }

    /// Opens what the plan screen asked for once it has gone, one sheet at a time: the Ultra choice, the sign-in form, or the account step.
    private func openAfterPlanScreen() {
        if let profileID = choiceAfterPaywall {
            choiceAfterPaywall = nil
            Self.logger.info("⟦setup⟧ Plan row: opening the Ultra choice for the saved YourPods account")
            choiceOpenFor = profileID
            modeSheet = .choice(profileID: profileID)
            return
        }
        if signInAfterPaywall {
            signInAfterPaywall = false
            guard let coordinator = playerManager.ultraMode else {
                Self.logger.info("⟦setup⟧ Plan row: sign in again ignored, no coordinator")
                return
            }
            Self.logger.info("⟦setup⟧ Plan row: opening the Ultra-only account's sign-in form")
            modeSheet = .signIn(UltraSignInAgainModel(coordinator: coordinator, onSignedIn: { modeSheet = nil }))
            return
        }
        openAccountIfAsked()
    }

    /// After the Ultra choice opened from the plan screen: a Keep or a completed Move brings the plan screen back, which now sells Ultra
    /// to that account. A dismissed choice changed nothing and opens nothing. Runs however the sheet went, a swipe included.
    private func afterModeSheet() {
        guard let profileID = choiceOpenFor else { return }
        choiceOpenFor = nil
        guard Self.reopensPlanScreen(afterChoiceFor: profileID, activeProfileID: settings.activeProfileId,
                                     modeProfileID: settings.ultraOnlyProfileID) else {
            Self.logger.debug("⟦setup⟧ Plan row: the Ultra choice closed with nothing chosen")
            return
        }
        Self.logger.info("⟦setup⟧ Plan row: a choice was made for the YourPods account; opening the plan screen again")
        showPaywall = true
    }

    /// Pro needs a YourPods account: a Vault library moves to it; any other setup adds it as a profile.
    private var accountEntry: SyncSetupEntry {
        Self.accountEntry(active: settings.activeProfile, podcastCount: podcastManager.subscriptions.count,
                          hasYourPodsProfile: Self.hasSavedYourPodsProfile(in: ServerProfile.loadSaved()))
    }

    /// Opens the account step after the plan screen has gone: one sheet at a time.
    private func openAccountIfAsked() {
        guard openAccountAfterPaywall else {
            Self.logger.debug("⟦setup⟧ Plan row: the plan screen closed without asking for the account step")
            return
        }
        Self.logger.info("⟦setup⟧ Plan row: opening the account step for \(pendingPlan == .ultra ? "Ultra" : "Pro", privacy: .public)")
        openAccountAfterPaywall = false
        showAccountSetup = true
    }

    /// The way into the sync setup from the Pro sheet. The Vault profile's library moves to the account (Connect to
    /// Sync); with any other active profile the account is added beside it. The caller opens it only when no YourPods
    /// profile is saved, so the YourPods row of the choice screen is never the disabled "Already added" one; the saved state is
    /// still passed on, so either entry refuses a second account.
    static func accountEntry(active: ServerProfile?, podcastCount: Int, hasYourPodsProfile: Bool = false) -> SyncSetupEntry {
        if let active, active.isLocal {
            return .connectVault(profileID: active.id, podcastCount: podcastCount, hasYourPodsProfile: hasYourPodsProfile)
        }
        return .addAccount(offersLocal: false, hasYourPodsProfile: hasYourPodsProfile)
    }

    /// Whether the Ultra choice made a choice for `profileID`. It is offered only with the mode absent and that profile inactive, so the
    /// mode now naming it (Keep) or it now being the sync (a completed Move) is the answer.
    static func reopensPlanScreen(afterChoiceFor profileID: String, activeProfileID: String?, modeProfileID: String?) -> Bool {
        modeProfileID == profileID || activeProfileID == profileID
    }

    /// Whether a YourPods account is already saved on this device, active or not (one per device, as Add Account has it).
    static func hasSavedYourPodsProfile(in profiles: [ServerProfile]) -> Bool {
        profiles.contains { $0.profileType == .yourpodsPro && !$0.isLocal }
    }
}
