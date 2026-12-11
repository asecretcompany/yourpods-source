import os
import SwiftUI

/// First launch: the welcome screen, then the one sync-setup flow. Vault is one tap away, sync sits behind the
/// one unlock sheet, and nothing of YourPods' servers is contacted before the listener chooses a YourPods account.
///
/// The flow is embedded in the cover `ContentView` presents, which injects the six managers it reads. That cover cannot
/// be swiped away, so the flow always ends through `onFinish`.
struct OnboardingView: View {
    @Environment(SettingsManager.self) private var settingsManager
    @Environment(PodcastManager.self) private var podcastManager
    @Environment(NavigationState.self) private var navigationState
    @Environment(EntitlementStore.self) private var entitlements
    @Environment(SubscriptionManager.self) private var subscriptionManager
    @Environment(PlayerManager.self) private var playerManager
    @Environment(\.dismiss) private var dismiss
    @Environment(\.podcastImporter) private var podcastImporter

    @State private var showSetup = false
    @State private var showImportStep = false
    /// The profile setup made (Vault, or the account just connected). Back on the import step takes it away again.
    @State private var setupProfileID: String?

    /// Where onboarding lands.
    private enum Landing {
        case addPodcasts, library, search(String?)
    }

    var body: some View {
        // A ZStack, not a Group: a Group hands its modifiers to each child, so the App Store check below would run again
        // whenever the welcome page and the flow swap. A ZStack is one view, and the check runs once, when this screen does.
        ZStack {
            if showImportStep, let podcastImporter {
                ImportSourceView(importer: podcastImporter, presentation: .onboarding,
                                 onNotNow: { completeOnboarding(then: .addPodcasts) },
                                 onBack: setupProfileID == nil ? nil : { Task { await backToSetupChoice() } },
                                 onSearch: { completeOnboarding(then: .search($0)) },
                                 onAdded: { completeOnboarding(then: .library) })
            } else if showSetup {
                SyncSetupView(entry: .onboarding, onCreateVault: {
                    setupProfileID = try await createVaultProfile()
                }) { finish in await finishSetup(finish) }
            } else {
                WelcomePage { showSetup = true }
            }
        }
        #if os(iOS)
        .background(Color(.systemBackground))
        #else
        .background(Color(nsColor: .windowBackgroundColor))
        #endif
        .task {
            // In an App Store build the App Store check runs here, so screen 2 already
            // knows whether this person bought the app before. TestFlight and Xcode builds skip it.
            await entitlements.checkAppStorePurchaseInStoreBuild()
        }
    }

    // MARK: - Finishing

    /// After setup: the import step when the rule offers it, or a file is waiting (held, or already an open review), else
    /// straight in.
    private func finishSetup(_ finish: SyncSetupFinish) async {
        switch finish {
        case .cancelled, .ultraOnly:
            showSetup = false
            return
        case .vault:
            // SyncSetupView awaited creation before delivering this confirmed outcome.
            break
        case .connected:
            setupProfileID = settingsManager.activeProfileId
        }
        let offer = OnboardingImportRule.shouldOffer(finish: finish, libraryCount: podcastManager.subscriptions.count)
        if podcastImporter != nil,
           OnboardingImportRule.shouldShowImportStep(offer: offer, hasReview: podcastImporter?.review != nil,
                                                     hasHeld: podcastImporter?.hasHeldInput == true) {
            showImportStep = true
        } else {
            completeOnboarding(then: .addPodcasts)
        }
    }

    /// "Keep it on this iPhone", or "Not now" anywhere: a Vault profile. The profile is saved, made active, its
    /// episode-action scope swapped, and only then is the (absent) sync client wired, the order every profile
    /// activation uses.
    private func createVaultProfile() async throws -> String {
        let profile = ServerProfile(name: "Vault Mode")
        let original = ServerProfile.loadSaved()
        let profiles = original + [profile]
        let encoded = try JSONEncoder().encode(profiles)
        let oldID = settingsManager.activeProfileId
        podcastManager.cancelActiveSync()
        try await podcastManager.withDiscoveryBindingPublication(profile: profile, activeProfileID: profile.id, client: nil) {
            guard ServerProfile.loadSaved() == original, settingsManager.activeProfileId == oldID else {
                throw PodcastManager.DiscoveryPublicationError.savedProfilesChanged
            }
            UserDefaults.standard.set(encoded, forKey: "serverProfiles")
            settingsManager.activeProfileId = profile.id
            podcastManager.switchActiveProfile(to: profile.id)
            podcastManager.setSyncClient(nil, deviceId: "local")
            podcastManager.loadSubscriptions()
        }
        return profile.id
    }

    /// Back on the import step: the profile setup made goes, and the flow starts again on "Where should
    /// your podcasts live?". The setup view is rebuilt when it comes back, so it opens on that screen with a new flow.
    private func backToSetupChoice() async {
        guard let profileID = setupProfileID else { return }
        // The app's sign-out pair: Firebase's, then the manager's, whose hook tells the Ultra account resolver.
        let signOut: @MainActor () async -> Void = { [subscriptionManager] in
            await FirebaseAuthProvider().signOut()
            subscriptionManager.signOut()
        }
        let signsOut: Bool
        do {
            // An undo of the Ultra-only account's profile retires that account through `signOut`, and then returns false.
            signsOut = try await OnboardingSetupUndo.removeProfile(profileID, podcastManager: podcastManager,
                                                                  settings: settingsManager,
                                                                  ultraDeviceState: playerManager.ultraDeviceState,
                                                                  signOut: signOut)
        } catch {
            Logger(subsystem: "com.yourpods", category: "sync-setup").error("Setup undo was not committed: \(error.localizedDescription)")
            return
        }
        setupProfileID = nil
        entitlements.pruneAccountVerdicts()
        showImportStep = false
        guard signsOut else { return }
        await signOut()
    }

    private func completeOnboarding(then landing: Landing) {
        settingsManager.hasCompletedOnboarding = true
        dismiss()

        // Navigate once the cover has gone.
        Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(300))
            switch landing {
            case .addPodcasts: navigationState.switchToAddPodcasts()
            case .library: navigationState.switchToLibrary()
            case .search(let query): navigationState.searchForPodcast(named: query)
            }
        }
    }
}

/// Back on onboarding's import step: takes away the profile setup just made, the way Manage Profiles
/// deletes one, so the listener can choose again without the first choice staying behind as a second profile.
@MainActor
enum OnboardingSetupUndo {
    private static let logger = Logger(subsystem: "com.yourpods", category: "sync-setup")

    /// Removes the saved profile `profileID` with its stored password and profile-scoped data, and, when it is the active
    /// one, runs as Vault with no profile, as before setup. Returns whether the YourPods session it synced with must now be
    /// signed out; the caller does that, as it is asynchronous.
    ///
    /// Ultra, as `ProfileSelectionView.removeProfiles` does it: when the profile removed is the one
    /// the Ultra-only mode is in effect for, `ultraDeviceState.retire` signs that account out through `signOut` (the caller's pair,
    /// Firebase's sign-out and `SubscriptionManager.signOut()`), clears the mode and the account's device state, and this returns
    /// false, as the sign-out is done. Otherwise a stored mode that names the removed profile is cleared alone, nothing is signed
    /// out here, and the return value is today's. With the mode absent, or no `ultraDeviceState`, nothing changes. (`signOut` is
    /// optional rather than defaulting to `{}`: a brace in the signature would hide the body from the route guards that scan it.)
    @discardableResult
    static func removeProfile(_ profileID: String, podcastManager: PodcastManager, settings: SettingsManager,
                              ultraDeviceState: UltraDeviceState? = nil,
                              signOut: (@MainActor () async -> Void)? = nil) async throws -> Bool {
        let original = ServerProfile.loadSaved()
        guard let removed = original.first(where: { $0.id == profileID }) else {
            logger.error("⟦setup⟧ undo: profile is not among the saved profiles")
            return false
        }
        let remaining = original.filter { $0.id != profileID }
        let encoded = try JSONEncoder().encode(remaining)
        // Read before the profile goes: afterwards the resolver reads the mode as absent.
        let retiring = ultraDeviceState?.accountToRetire(removing: [removed])
        let oldID = settings.activeProfileId
        let removesActive = oldID == profileID
        let nextID = removesActive ? nil : oldID
        let target = remaining.first { $0.id == nextID }
        let client = removesActive ? nil : podcastManager.currentSyncClient
        let owner = EpisodeDiscoveryOwner.key(profile: removed, activeProfileID: profileID)
        if removesActive { podcastManager.cancelActiveSync() }
        try await podcastManager.withDiscoveryBindingPublication(profile: target, activeProfileID: nextID,
            client: client, retiringOwners: [owner]) {
            guard ServerProfile.loadSaved() == original, settings.activeProfileId == oldID else {
                throw PodcastManager.DiscoveryPublicationError.savedProfilesChanged
            }
            KeychainHelper.shared.deletePassword(forProfileId: profileID)
            podcastManager.clearProfileData(profileId: profileID)
            UserDefaults.standard.set(encoded, forKey: "serverProfiles")
            if removesActive {
                settings.activeProfileId = nil
                podcastManager.switchActiveProfile(to: nil)
                podcastManager.setSyncClient(nil, deviceId: "local")
                podcastManager.loadSubscriptions()
            }
        }
        logger.info("⟦setup⟧ undo: removed the profile setup made, back to the choice")
        if let retiring, let ultraDeviceState {
            if signOut == nil {
                // Nothing would sign the account out, and its profile is gone: it would stay signed in with no home.
                logger.error("⟦setup⟧ undo: the Ultra-only account is retired but the caller gave no sign-out; it stays signed in")
            }
            await ultraDeviceState.retire(account: retiring, signOut: { await signOut?() })
            return false
        }
        ultraDeviceState?.forgetMode(ifNaming: [removed])
        return signsOut(removing: removed, remaining: remaining)
    }

    /// A YourPods profile syncs with Firebase's session, so removing one signs it out, unless a remaining YourPods profile
    /// on a server belongs to the same account (the rule `SyncSetupConnector` keeps for a held account). Vault and gPodder
    /// profiles have no session.
    static func signsOut(removing profile: ServerProfile, remaining: [ServerProfile]) -> Bool {
        guard profile.profileType == .yourpodsPro, !profile.isLocal, let account = profile.username else { return false }
        return !EntitlementStore.savedProfileUsesSession(of: account, in: remaining)
    }
}

// MARK: - Welcome

/// The welcome page (the first onboarding screen, with the everywhere hero of Getting Started): the everywhere picture as the hero,
/// "Welcome to YourPods" and the welcome line under it, then the promise over Get Started. Its own view, taking plain values and
/// reading only `\.dynamicTypeSize`, so it renders on its own and the Mac sheet needs nothing injected for it.
///
/// - The hero runs the page's full width and, on a phone, past it (`EverywhereLayout.Style.hero`); the words and the footer keep
///   the page inset and are capped at `WelcomeLayout.maxTextWidth`, so on iPad and Mac they keep a readable measure.
/// - The hero and the words are one group with equal space above and below it. When the page is short the hero gives way first,
///   down to `EverywhereLayout.minimumHeight`; the words keep their full height, and past that the page scrolls
///   (`WelcomeColumn`).
/// - At the largest text sizes the promise joins the scrolling words rather than crowd the button; whenever the words run past
///   the bottom, a faded edge and a chevron say there is more.
/// - Get Started sits below the scroll view, so it is always on screen.
struct WelcomePage: View {
    /// What Get Started does.
    let onGetStarted: () -> Void

    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    /// Whether the words run on below the scroll view's bottom edge. Written only when that changes.
    @State private var moreBelow = false

    /// The page's side inset. The hero ignores it; the words and the footer keep it.
    private static let welcomeInset: CGFloat = WelcomeLayout.inset

    var body: some View {
        let promiseScrolls = dynamicTypeSize.isAccessibilitySize
        let promise = Text("No ads. No tracking. Ever.")
            .font(.body.weight(.medium))
            .foregroundStyle(Color.primary.opacity(WelcomeLayout.promiseOpacity))
            .multilineTextAlignment(.center)
            .fixedSize(horizontal: false, vertical: true)
        return VStack(spacing: 20) {
            GeometryReader { viewport in
                ScrollView {
                    WelcomeColumn(viewportHeight: viewport.size.height) {
                        EverywhereVisual(macIsOnTheAppStore: GetStartedLinks.macIsOnTheAppStore, style: .hero)

                        VStack(spacing: 12) {
                            Text("Welcome to YourPods")
                                .font(.largeTitle.bold())
                                .multilineTextAlignment(.center)
                                .accessibilityAddTraits(.isHeader)

                            Text(EverywhereRows.welcomeLine)
                                .font(.title3)
                                .foregroundStyle(Color.primary.opacity(WelcomeLayout.lineOpacity))
                                .multilineTextAlignment(.center)

                            if promiseScrolls {
                                promise
                                    .padding(.top, 12)
                            }
                        }
                        .fixedSize(horizontal: false, vertical: true)
                        .frame(maxWidth: WelcomeLayout.maxTextWidth)
                        .padding(.horizontal, Self.welcomeInset)
                    }
                }
                .scrollBounceBehavior(.basedOnSize)
                .scrollIndicatorsFlash(onAppear: true)
                .onScrollGeometryChange(for: Bool.self) { geometry in
                    WelcomeLayout.hasMoreBelow(contentHeight: geometry.contentSize.height, visibleMaxY: geometry.visibleRect.maxY)
                } action: { _, more in
                    moreBelow = more
                }
                .overlay(alignment: .bottom) {
                    if moreBelow { moreBelowCue }
                }
            }

            VStack(spacing: 20) {
                if !promiseScrolls {
                    promise
                }

                Button {
                    onGetStarted()
                } label: {
                    Text("Get Started")
                        .font(.headline)
                        .multilineTextAlignment(.center)
                        .frame(maxWidth: .infinity)
                        .padding()
                        .background(Color.accentColor)
                        .foregroundColor(.white)
                        .clipShape(RoundedRectangle(cornerRadius: 14))
                }
                // A custom label: without `.plain` macOS draws its button bezel around it.
                .buttonStyle(.plain)
                .padding(.horizontal, 32)
                .padding(.bottom, 48)
            }
            .frame(maxWidth: WelcomeLayout.maxTextWidth)
            .padding(.horizontal, Self.welcomeInset)
        }
        .padding(.vertical, Self.welcomeInset)
    }

    /// The words fading under the scroll view's bottom edge, and a chevron: there is more below. Decorative (VoiceOver reads the
    /// words themselves), and it never takes a touch from the scroll view.
    private var moreBelowCue: some View {
        VStack(spacing: 0) {
            LinearGradient(colors: [Self.pageBackground.opacity(0), Self.pageBackground], startPoint: .top, endPoint: .bottom)
                .frame(height: 40)
            Image(systemName: "chevron.compact.down")
                .font(.title2.weight(.semibold))
                .dynamicTypeSize(...DynamicTypeSize.xxxLarge)
                .foregroundStyle(.secondary)
                .frame(maxWidth: .infinity)
                .padding(.bottom, 4)
                .background(Self.pageBackground)
        }
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }

    /// The page's background, the same as `OnboardingView`'s, for the fade at the bottom edge.
    private static var pageBackground: Color {
        #if os(iOS)
        Color(.systemBackground)
        #else
        Color(nsColor: .windowBackgroundColor)
        #endif
    }
}

/// The welcome page's measures and the rule for what gives way when it is short. Pure, so each is pinned in
/// `WelcomePageLayoutTests`.
enum WelcomeLayout {
    /// The page's side inset for the words and the footer.
    static let inset: CGFloat = 16
    /// The widest the words and the footer get (iPad, Mac): a readable measure while the hero stays wide.
    static let maxTextWidth: CGFloat = 420
    /// Between the hero and "Welcome to YourPods".
    static let heroToWords: CGFloat = 28
    /// The least space above the group, and below it.
    static let minimumEdge: CGFloat = 24
    /// The welcome line's opacity of the primary colour: under the title, over the promise.
    static let lineOpacity: Double = 0.78
    /// The promise's: quieter than the welcome line, and still 4.5:1 on the page in both appearances, on the Mac too, where the
    /// primary colour is itself 85% opaque.
    static let promiseOpacity: Double = 0.66

    /// The hero's height in a viewport `viewport` tall above words `words` tall: its `natural` height when there is room, else
    /// what the words and the edges leave, but never less than `minimum`. The words never give way; the page scrolls instead.
    static func heroHeight(viewport: CGFloat, words: CGFloat, natural: CGFloat, minimum: CGFloat) -> CGFloat {
        let room = viewport - words - heroToWords - 2 * minimumEdge
        return max(min(natural, room), min(natural, minimum))
    }

    /// The scrolling content's height: the viewport, or more when the group and its edges need more (then it scrolls).
    static func contentHeight(viewport: CGFloat, hero: CGFloat, words: CGFloat) -> CGFloat {
        max(viewport, hero + heroToWords + words + 2 * minimumEdge)
    }

    /// The hero's top: the group centred in the content, so the space above it matches the space below.
    static func groupTop(viewport: CGFloat, hero: CGFloat, words: CGFloat) -> CGFloat {
        (contentHeight(viewport: viewport, hero: hero, words: words) - (hero + heroToWords + words)) / 2
    }

    /// Whether content `contentHeight` tall runs on past the visible bottom `visibleMaxY` (by more than a few points).
    static func hasMoreBelow(contentHeight: CGFloat, visibleMaxY: CGFloat) -> Bool {
        contentHeight - visibleMaxY > 6
    }
}

/// The welcome page's scrolling column: the hero, then the words, as `WelcomeLayout` places them. Its first subview is the hero,
/// its second the words; the words are measured first and the hero gets what is left of `viewportHeight` (see
/// `WelcomeLayout.heroHeight`).
struct WelcomeColumn: Layout {
    /// The scroll view's visible height, which its content cannot otherwise know.
    let viewportHeight: CGFloat

    private func measure(width: CGFloat, subviews: Subviews) -> (hero: CGFloat, words: CGFloat) {
        guard subviews.count == 2 else { return (0, 0) }
        let words = subviews[1].sizeThatFits(ProposedViewSize(width: width, height: nil)).height
        let natural = subviews[0].sizeThatFits(ProposedViewSize(width: width, height: nil)).height
        let hero = WelcomeLayout.heroHeight(viewport: viewportHeight, words: words, natural: natural,
                                            minimum: EverywhereLayout.minimumHeight)
        return (hero, words)
    }

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let width = proposal.width.flatMap { $0.isFinite ? $0 : nil } ?? 402
        let (hero, words) = measure(width: width, subviews: subviews)
        return CGSize(width: width, height: WelcomeLayout.contentHeight(viewport: viewportHeight, hero: hero, words: words))
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        guard subviews.count == 2 else { return }
        let (hero, words) = measure(width: bounds.width, subviews: subviews)
        let top = bounds.minY + WelcomeLayout.groupTop(viewport: viewportHeight, hero: hero, words: words)
        subviews[0].place(at: CGPoint(x: bounds.minX, y: top), proposal: ProposedViewSize(width: bounds.width, height: hero))
        subviews[1].place(at: CGPoint(x: bounds.midX, y: top + hero + WelcomeLayout.heroToWords), anchor: .top,
                          proposal: ProposedViewSize(width: bounds.width, height: words))
    }
}
