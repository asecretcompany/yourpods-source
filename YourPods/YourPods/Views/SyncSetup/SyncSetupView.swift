import os
import SwiftUI

/// The one sync-setup flow: where your podcasts live, the YourPods card, the own-server list and the forms.
/// Onboarding, Settings → Add Account and the Vault profile's Connect to Sync all present it, and inject the six
/// managers it reads (on the Mac a sheet inherits no environment).
struct SyncSetupView: View {
    let entry: SyncSetupEntry
    var startAt: SyncSetupStep = .choose
    /// Called once after successful `onFinish`, when the flow ends connected, with where the library went. Connect to Sync
    /// confirms by it: after Keep It Separate the Vault library is not what syncs.
    var onConnected: ((LibraryPlacement) -> Void)?
    /// Called after any requested Vault creation commits; failures remain retryable in the flow.
    var onCreateVault: (@MainActor () async throws -> Void)? = nil
    let onFinish: @MainActor (SyncSetupFinish) async throws -> Void

    private static let logger = Logger(subsystem: "com.yourpods", category: "sync-setup")

    @Environment(SettingsManager.self) private var settings
    @Environment(PodcastManager.self) private var podcastManager
    @Environment(PlayerManager.self) private var playerManager
    @Environment(DownloadManager.self) private var downloadManager
    @Environment(SubscriptionManager.self) private var subscriptionManager
    @Environment(EntitlementStore.self) private var entitlements
    @State private var flow: SyncSetupFlow?
    @State private var completionTask: Task<Void, Never>?

    var body: some View {
        // A ZStack, not a Group: a Group hands its modifiers to each child, so swapping the spinner for the screens
        // would fire onDisappear and onAppear. A ZStack is one view, and they fire once, when this screen does.
        ZStack {
            if let flow {
                SyncSetupScreens(flow: flow)
                    .onChange(of: flow.finish) { _, finish in report(finish) }
                    // Onboarding is never dismissed from outside: it ends through `onFinish`, and on the Mac an inner `false`
                    // here would override the cover's own `.interactiveDismissDisabled()` and let Esc close it. Elsewhere a
                    // held account, a screen with no Not Now and a running call must not be swiped away.
                    .interactiveDismissDisabled(entry == .onboarding || flow.heldAccount != nil || flow.isWorking || !flow.offersNotNow)
            } else {
                ProgressView()
                    .accessibilityLabel("Loading")
            }
        }
        .onAppear { makeFlowIfNeeded() }
        // Whatever takes the screen away with the flow unfinished, no signed-in account is left behind with no profile.
        .onDisappear {
            completionTask?.cancel()
            discardHeldAccountIfAbandoned()
        }
    }

    private func makeFlowIfNeeded() {
        guard flow == nil else {
            Self.logger.debug("⟦setup⟧ SyncSetupView appeared again: keeping its flow")
            return
        }
        let settings = settings
        let podcastManager = podcastManager
        let playerManager = playerManager
        let downloadManager = downloadManager
        let connector = SyncSetupConnector(
            settings: settings, podcastManager: podcastManager, entitlements: entitlements,
            subscriptions: subscriptionManager,
            runFirstSync: {
                // The first sync goes through the factory like every other, with the listener's strategy,
                // and its conflicts reach the conflict sheet when that strategy is to ask.
                let strategy = settings.syncConflictStrategy
                let conflicts = await podcastManager.refreshAndSync(playerManager: playerManager,
                                                                    downloadManager: downloadManager,
                                                                    settingsManager: settings, strategy: strategy)
                playerManager.deliverConflicts(conflicts, strategy: strategy)
            },
            // The Ultra choice beside the listener's own sync. Nil (not yet wired) keeps today's flow exactly.
            ultraMode: playerManager.ultraMode)
        flow = SyncSetupFlow(entry: entry, services: connector, startAt: startAt)
    }

    /// The actual presenter callback boundary, shared by Add Account and onboarding.
    func complete(_ finish: SyncSetupFinish) async throws {
        try Task.checkCancellation()
        if finish == .vault { try await onCreateVault?() }
        try await onFinish(finish)
        if finish == .connected { onConnected?(flow?.placement ?? .merge) }
    }

    private func report(_ finish: SyncSetupFinish?) {
        guard finish != nil, let flow else { return }
        completionTask = Task { await flow.reportFinish(using: complete) }
    }

    private func discardHeldAccountIfAbandoned() {
        guard let flow else {
            Self.logger.debug("⟦setup⟧ SyncSetupView disappeared before its flow was made")
            return
        }
        guard flow.finish == nil else {
            Self.logger.debug("⟦setup⟧ SyncSetupView disappeared after the flow finished: nothing to discard")
            return
        }
        Task { await flow.discardHeldAccountIfAny() }
    }
}

/// One screen per step of `SyncSetupFlow`, the toolbar, the unlock sheet and the onboarding Pro offer.
struct SyncSetupScreens: View {
    @Bindable var flow: SyncSetupFlow
    @Environment(EntitlementStore.self) private var entitlements
    @Environment(SubscriptionManager.self) private var subscriptionManager
    @Environment(SettingsManager.self) private var settings
    /// Read as an optional and handed to the Pro offer, the plan screen, for its Ultra card.
    @Environment(UltraOfferModel.self) private var ultraOfferModel: UltraOfferModel?

    var body: some View {
        NavigationStack {
            #if os(macOS)
            // A Mac sheet shows no toolbar for this stack, so Back and Not Now were missing on every screen. They sit in a bar of their own above the screen instead.
            content
                .safeAreaInset(edge: .top, spacing: 0) {
                    HStack {
                        if flow.canGoBack { backButton }
                        Spacer()
                        if flow.offersNotNow { notNowButton }
                    }
                    .padding(.horizontal, 16)
                    .padding(.vertical, 10)
                }
            #else
            content
                .toolbar {
                    if flow.canGoBack {
                        ToolbarItem(placement: .navigation) { backButton }
                    }
                    if flow.offersNotNow {
                        ToolbarItem(placement: .cancellationAction) { notNowButton }
                    }
                }
            #endif
        }
        #if os(macOS)
        .frame(minWidth: 480, minHeight: 560)
        #endif
        .syncUnlockSheet(isPresented: $flow.isUnlockPresented, entitlements: entitlements) {
            Task { await flow.unlockSucceeded() }
        }
        .sheet(isPresented: proOfferPresented) {
            NavigationStack {
                ProPaywallView(onSkip: { flow.proOfferClosed() })
            }
            // A Mac sheet inherits no environment (MacSheetEnvironmentSweepTests).
            .environment(subscriptionManager)
            .environment(entitlements)
            .environment(settings)
            .environment(ultraOfferModel)
        }
    }

    private var backButton: some View {
        #if os(macOS)
        Button { Task { await flow.back() } } label: {
            Label { Text(SyncSetupCopy.back) } icon: { Image(systemName: "chevron.left").accessibilityHidden(true) }
        }
        .disabled(flow.isWorking)
        #else
        AdaptiveToolbarButton(SyncSetupCopy.back, systemImage: "chevron.left", semantic: .action) {
            Task { await flow.back() }
        }
        .disabled(flow.isWorking)
        #endif
    }

    private var notNowButton: some View {
        AdaptiveToolbarButton("Not Now", systemImage: "xmark", semantic: .cancel) { Task { await flow.notNow() } }
            .disabled(flow.isWorking)
    }

    /// The onboarding Pro offer, once, after an unlocked non-Pro account signed in.
    private var proOfferPresented: Binding<Bool> {
        Binding(get: { flow.step == .proOffer && flow.finish == nil },
                set: { presented in if !presented { flow.proOfferClosed() } })
    }

    @ViewBuilder private var content: some View {
        switch flow.step {
        case .choose, .chooseSync: SyncChoiceScreen(flow: flow)
        case .yourPods(let notice): YourPodsCardScreen(flow: flow, notice: notice)
        case .ownServer: OwnServerListScreen(flow: flow)
        case .serverForm(let kind): ServerFormScreen(flow: flow, kind: kind)
        case .account(let intent): YourPodsAccountForm(flow: flow, intent: intent)
        case .proOffer: YourPodsAccountForm(flow: flow, intent: .signIn)
        case .ultraChoice(let offer): SyncSetupUltraChoiceStep(flow: flow, offer: offer)
        case .movedNotice(let host): UltraMovedNotice(host: host, onDone: { flow.movedNoticeClosed() })
        }
    }
}

/// The Ultra choice inside the setup flow. The pick is this screen's own until Continue, starting on the
/// offer's preselection; the flow acts on the option the screen drew as selected. `UltraChoiceScreen` carries the VoiceOver labels,
/// values and announcements, and reads no environment.
private struct SyncSetupUltraChoiceStep: View {
    let flow: SyncSetupFlow
    let offer: UltraChoiceOffer
    @State private var selection: UltraChoice?

    var body: some View {
        UltraChoiceScreen(offer: offer, selection: Binding(get: { selection ?? offer.preselected }, set: { selection = $0; flow.ultraPickChanged() }),
                          isWorking: flow.isWorking, errorMessage: flow.errorMessage,
                          onContinue: { drawn in Task { await flow.chooseUltra(drawn.selection) } },
                          onUnlockSync: { flow.unlockSyncFromTheChoice() })
    }
}

/// The title and subtitle at the top of the choice, card and own-server screens. The title is a header for VoiceOver.
struct SyncSetupHeader: View {
    let title: LocalizedStringResource
    let subtitle: LocalizedStringResource

    var body: some View {
        VStack(spacing: 8) {
            Text(title)
                .font(.title.bold())
                .multilineTextAlignment(.center)
                .accessibilityAddTraits(.isHeader)
            Text(subtitle)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
        }
        .padding(.bottom, 8)
    }
}

/// An error under a form or card. VoiceOver is told when it appears: it lands away from the button just pressed.
struct SyncSetupErrorLine: View {
    let message: String

    var body: some View {
        Label {
            Text(verbatim: message)
        } icon: {
            Image(systemName: "exclamationmark.triangle").accessibilityHidden(true)
        }
        .font(.callout)
        .foregroundStyle(.red)
        // A new message is a new view, so it is announced even when the line never left the screen.
        .id(message)
        .onAppear { AccessibilityNotification.Announcement(message).post() }
    }
}

/// The one-time Sync Unlock line under the choices. It names no price.
struct SyncUnlockFooter: View {
    @Environment(EntitlementStore.self) private var entitlements

    var body: some View {
        Text(SyncChoiceCopy.unlockFooter(unlocked: entitlements.syncUnlocked))
            .font(.footnote)
            .foregroundStyle(.secondary)
            .multilineTextAlignment(.center)
            .padding(.top, 8)
    }
}
