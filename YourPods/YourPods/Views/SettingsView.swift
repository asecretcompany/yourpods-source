import SwiftUI
#if os(macOS)
import UserNotifications
#endif

/// Comprehensive settings screen with all app preferences.
struct SettingsView: View {

    /// The stepper's row label. `0` reads as **Off** rather than "0s Left", because at zero
    /// the clause does not bind at all — the 95% and Skip Outro clauses still decide the
    /// episode. "0s Left" would promise the opposite: that only a literal 100% counts.
    static func completionRemainingLabel(_ seconds: Int) -> String {
        guard seconds > 0 else {
            return String(localized: "settings.playback.completionRemaining.off",
                          defaultValue: "Mark Played With: Off",
                          comment: "Settings stepper row label when the mark-played-early rule is switched off. The episode is then only counted as finished by the other rules.")
        }
        return String(localized: "settings.playback.completionRemaining",
                      defaultValue: "Mark Played With: \(DurationFormatting.compact(TimeInterval(seconds))) Left",
                      comment: "Settings stepper row label: how much of an episode may be left and still count as finished. The argument is an already-formatted short duration such as '1m' or '45s'.")
    }

    /// VoiceOver reads the value separately from the label, so it gets the spoken duration
    /// form — `one minute`, not `1m`.
    static func completionRemainingSpokenValue(_ seconds: Int) -> String {
        guard seconds > 0 else {
            return String(localized: "a11y.settings.completionRemaining.off",
                          defaultValue: "Off",
                          comment: "VoiceOver value spoken when the mark-played-early setting is switched off.")
        }
        return String(localized: "a11y.settings.completionRemaining.value",
                      defaultValue: "\(DurationFormatting.spoken(seconds)) left",
                      comment: "VoiceOver value for the mark-played-early setting, e.g. 'one minute left'. The argument is an already-spoken duration.")
    }

    /// The resolved localization's own name for itself — "Deutsch", not
    /// "German". A user who has the app in a language they read expects to see
    /// that language named the way they name it.
    static var currentLanguageName: String {
        let code = TranslationDisclosurePolicy.resolvedLocalization()
        let locale = Locale(identifier: code)
        return locale.localizedString(forIdentifier: code)?.localizedCapitalized
            ?? Locale.current.localizedString(forIdentifier: code)?.localizedCapitalized
            ?? code
    }
    /// The catalog key of the footer under the Show Tips rows. "Show Tips Again" applies at the next launch (`TipsReset`),
    /// so this is the next-launch wording. `tipsFooter` must name the same key (`TipsSettingsTests`).
    static let tipsFooterKey = "settings.tips.footer.nextLaunch"

    /// The footer under the Show Tips rows, and what VoiceOver announces after "Show Tips Again".
    static var tipsFooter: String {
        String(localized: "settings.tips.footer.nextLaunch", defaultValue: "Tips you’ve already seen can appear again the next time you open YourPods.",
               comment: "Footer under the tips rows in Settings, About section, also spoken aloud when the 'Show Tips Again' button is activated. Says the reset takes effect the next time the app is opened. A full sentence with a full stop.")
    }

    @Environment(SettingsManager.self) private var settings
    @Environment(PodcastManager.self) private var podcastManager
    @Environment(PlayerManager.self) private var playerManager
    @Environment(DownloadManager.self) private var downloadManager
    @Environment(SubscriptionManager.self) private var subscriptionManager
    // Read here only so the Manage Profiles sheet can hand it on: a macOS sheet inherits nothing.
    @Environment(EntitlementStore.self) private var entitlements
    // Ultra's flag draws the Topics section, and the Manage Profiles sheet hands the key on (below): a macOS sheet inherits nothing.
    // An optional key, never `@Environment(UltraStore.self)`: a missing object traps the sheet window, a missing key reads nil.
    @Environment(\.ultraStore) private var ultraStore
    // The Ultra offer (the plan line, and Buy for an account without Ultra) is loaded when Settings appears, so every account asks, with or
    // without the flag. An optional read: a macOS sheet inherits nothing (the hidden-Settings sheet), and a missing object traps there.
    @Environment(UltraOfferModel.self) private var ultraOfferModel: UltraOfferModel?
    @Environment(\.savedListLibrary) private var savedListLibrary
    @Environment(\.podcastImporter) private var podcastImporter
    #if os(iOS)
    // Only the iOS source sheet navigates (Search, after it closes). The Mac's Settings window is its own scene and opens
    // its review in the main window, so it never reads this and a missing injection there can't trap.
    @Environment(NavigationState.self) private var navigationState
    // A pushed Ultra pane pops when the flag turns off (below). Not on the Mac: there `dismiss()` would close the Settings window.
    @Environment(\.dismiss) private var dismiss
    /// A search the import sheet asked for while it was still on screen. `nil` is no request; `.some(nil)` is a request with no
    /// name, which opens an empty Search. The sheet's `onDismiss` acts on it: `searchForPodcast` presents Search as a root
    /// sheet when its tab is hidden, and that can't happen while this sheet is still dismissing.
    @State private var pendingSearch: String??
    /// Set when the import sheet's Add closes it, and read by the sheet's `onDismiss` (like `pendingSearch`): the progress
    /// banner lives in Library, so Add goes there, as onboarding's does.
    @State private var showLibraryAfterReview = false
    #endif

    /// The sections to show: everything in the iPhone and iPad Settings tab, one tab's worth in
    /// the Mac Settings window (`SettingsPane`).
    private let pane: SettingsPane

    /// Whether this view brings its own `NavigationStack`. The Mac's tabs do; a category pushed from the iPhone and iPad
    /// Settings list (`SettingsHomeView`) is already inside one.
    private let embedsNavigationStack: Bool

    init(pane: SettingsPane = .all) {
        self.init(pane: pane, embedsNavigationStack: true)
    }

    init(pane: SettingsPane, embedsNavigationStack: Bool) {
        self.pane = pane
        self.embedsNavigationStack = embedsNavigationStack
    }
    
    @State private var showProfileSelection = false

    @State private var isExportingOPML = false
    @State private var isImportingPodcasts = false
    @State private var opmlExportURL: URL?
    @State private var isPushing = false
    @State private var isPulling = false
    @State private var showNotificationModePrompt = false
    @State private var showAutoHideFirstRun = false
    @State private var autoHideFirstRunCount = 0
    @State private var autoHideFirstRunComplete = false
    @State private var autoHideProgressTitle = ""
    @State private var autoHideProgressIndex = 0
    @State private var autoHideProgressTotal = 0
    
    var body: some View {
        OptionalNavigationStack(enabled: embedsNavigationStack) {
            Form {
                if pane.shows(.syncAndAccount) {
                // MARK: - Account
                Section {
                    SyncAccessStatusRow()

                    Button {
                        showProfileSelection = true
                    } label: {
                        Label("Manage Profiles", systemImage: "person.crop.circle")
                    }
                    
                    // Sync settings
                    Stepper("Sync Interval: \(settings.syncInterval)s",
                            value: Binding(
                                get: { settings.syncInterval },
                                set: { settings.syncInterval = $0 }
                            ), in: 10...300, step: 10)
                    
                    Picker("Conflict Resolution", selection: Binding(
                        get: { settings.syncConflictStrategy },
                        set: { settings.syncConflictStrategy = $0 }
                    )) {
                        Text("Always Server").tag(SyncStrategy.serverWins)
                        Text("Always Device").tag(SyncStrategy.deviceWins)
                        Text("Ask").tag(SyncStrategy.ask)
                    }

                    // Force sync buttons. A Vault library has no server to push to or pull from.
                    if SettingsAccountHeader.showsForceSync(activeProfile: settings.activeProfile) {
                        Button {
                            Task {
                                isPushing = true
                                // Force Push: push subscriptions AND episode actions to server
                                let conflicts = await podcastManager.forcePushToServer()
                                let strategy = settings.syncConflictStrategy
                                playerManager.deliverConflicts(conflicts, strategy: strategy, bypassStrategyGate: true)
                                isPushing = false
                            }
                        } label: {
                            HStack {
                                Label("Force Push to Server", systemImage: "arrow.up.circle")
                                if isPushing {
                                    Spacer()
                                    ProgressView()
                                }
                            }
                        }
                        .disabled(isPushing || isPulling)

                        Button {
                            Task {
                                isPulling = true
                                // Force Pull: reset timestamps and sync subscriptions + episode actions
                                let strategy = settings.syncConflictStrategy
                                let conflicts = try? await podcastManager.forcePullFromServer(
                                    strategy: strategy
                                )
                                if let conflicts {
                                    playerManager.deliverConflicts(conflicts, strategy: strategy)
                                }
                                isPulling = false
                            }
                        } label: {
                            HStack {
                                Label("Force Pull from Server", systemImage: "arrow.down.circle")
                                if isPulling {
                                    Spacer()
                                    ProgressView()
                                }
                            }
                        }
                        .disabled(isPushing || isPulling)
                    }

                    NavigationLink {
                        EpisodeActivityView()
                            .settingsBackBar()
                    } label: {
                        Label("Episode Activity", systemImage: "waveform")
                    }
                    
                    NavigationLink {
                        AboutSyncView()
                            .settingsBackBar()
                    } label: {
                        Label("About Account Types", systemImage: "info.circle")
                    }
                    
                    NavigationLink {
                        HistoryView()
                            .settingsBackBar()
                    } label: {
                        Label("Listening Stats", systemImage: "chart.bar")
                    }
                } header: {
                    let activeProfile = settings.activeProfile
                    let header = SettingsAccountHeader.resolve(
                        profileType: activeProfile?.profileType,
                        isLocal: activeProfile?.isLocal ?? false,
                        isPro: subscriptionManager.isPro,
                        isUltra: ultraStore?.isEnabled ?? false
                    )
                    Label {
                        AccountHeaderTitle(header)
                    } icon: {
                        Image(systemName: header.icon)
                    }
                }
                
                // MARK: - News from YourPods
                // Only with no YourPods account; the row decides that itself, from the settings the fetch gate reads.
                NewsFromYourPodsSettingsRow()

                // MARK: - YourPods Pro
                // The row decides whether it shows: it must outlive a Pro purchase made from its own sheets.
                ProNudgeRow()
                // MARK: - YourPods Ultra offer
                // Beside the Pro row, outside the Ultra flag: it is for an account without Ultra, and a free account can see both. It
                // decides from the offer model whether it shows, and it must outlive an Ultra purchase made from its own sheet.
                UltraOfferRow()
                // MARK: - The YourPods account used for Ultra only
                // Draws only while the mode is in effect, and decides that itself.
                UltraAccountSettingsSection()
                // MARK: - Delete Ultra history, for an account whose Ultra has lapsed (the sync contract `ultraHistory`)
                // While Ultra is on, the control sits at the bottom of the Ultra pane instead.
                if ultraStore?.isEnabled != true, ultraOfferModel?.activeAccountOffer?.ultraHistory == true {
                    UltraHistorySettingsSection(purger: playerManager.ultraHistoryPurger)
                }
                }
                
                if pane.shows(.general) {
                // MARK: - Appearance
                Section {
                    Picker("Appearance", selection: Binding(
                        get: { settings.appearance },
                        set: { settings.appearance = $0 }
                    )) {
                        Text("System").tag(AppAppearance.system)
                        Text("Light").tag(AppAppearance.light)
                        Text("Dark").tag(AppAppearance.dark)
                    }
                    .accessibilityHint("Choose Light, Dark, or follow the system color scheme")

                    #if os(iOS)
                    Picker("Tab Bar Style", selection: Binding(
                        get: { settings.tabBarDisplayMode },
                        set: { settings.tabBarDisplayMode = $0 }
                    )) {
                        Text("Text Only").tag(TabBarDisplayMode.textOnly)
                        Text("Icon Only").tag(TabBarDisplayMode.iconOnly)
                        Text("Text & Icon").tag(TabBarDisplayMode.textAndIcon)
                    }
                    .accessibilityHint("Show tab bar items as text only, icons only, or both")
                    #endif

                    RecentlyUpdatedSettingsLink()

                    Picker(String(localized: "settings.home.recentRows",
                                  defaultValue: "Recently Updated Rows",
                                  comment: "Settings row choosing how many rows of episode cards the Home screen's Recently Updated section shows. The choices are the numbers 1 to 4."),
                           selection: Binding(
                        get: { settings.recentRows },
                        set: { settings.recentRows = $0 }
                    )) {
                        ForEach(Array(RecentGridLayout.rowRange), id: \.self) { count in
                            Text(count.formatted()).tag(count)
                        }
                    }
                    .accessibilityHint(String(localized: "settings.home.recentRows.hint",
                                              defaultValue: "How many rows of episodes the Recently Updated section shows on Home",
                                              comment: "VoiceOver hint for the Recently Updated row-count setting."))

                    Picker(String(localized: "settings.home.recentArtwork",
                                  defaultValue: "Recently Updated Artwork",
                                  comment: "Settings row choosing how large the episode artwork is in the Home screen's Recently Updated section."),
                           selection: Binding(
                        get: { settings.recentArtworkSize },
                        set: { settings.recentArtworkSize = $0 }
                    )) {
                        Text(String(localized: "settings.home.recentArtwork.default",
                                    defaultValue: "Default",
                                    comment: "Artwork size option: the normal, larger episode artwork. Paired with Small."))
                            .tag(RecentArtworkSize.default)
                        Text(String(localized: "settings.home.recentArtwork.small",
                                    defaultValue: "Small",
                                    comment: "Artwork size option: roughly half-width episode artwork, fitting more cards per row. Paired with Default."))
                            .tag(RecentArtworkSize.small)
                    }
                    .accessibilityHint(String(localized: "settings.home.recentArtwork.hint",
                                              defaultValue: "Smaller artwork fits more episodes in each row",
                                              comment: "VoiceOver hint for the Recently Updated artwork size setting."))

                    NavigationLink {
                        HomeLayoutSettingsView()
                            .settingsBackBar()
                    } label: {
                        Label(String(localized: "settings.home.layout", defaultValue: "Home Screen",
                                     comment: "Title of the settings screen where the user chooses which sections appear on Home and in what order."),
                              systemImage: "square.grid.2x2")
                    }
                    .accessibilityHint(String(localized: "settings.home.layout.hint",
                                              defaultValue: "Choose which sections appear on Home and in what order",
                                              comment: "VoiceOver hint for the Home Screen layout settings row."))

                    // The Mac has no tab bar; the layout syncs, so it stays an iPhone and iPad edit.
                    #if os(iOS)
                    NavigationLink {
                        TabBarLayoutSettingsView()
                    } label: {
                        Label(String(localized: "settings.tabbar.layout", defaultValue: "Tab Bar",
                                     comment: "Title of the settings screen where the user chooses which tabs appear at the bottom of the app and in what order."),
                              systemImage: "square.split.bottomrightquarter")
                    }
                    .accessibilityHint(String(localized: "settings.tabbar.layout.hint",
                                              defaultValue: "Choose which tabs appear and in what order",
                                              comment: "VoiceOver hint for the Tab Bar layout settings row."))
                    #endif

                    NavigationLink {
                        QuickActionsSettingsView()
                            .settingsBackBar()
                    } label: {
                        Label(String(localized: "settings.quickActions", defaultValue: "Quick Actions",
                                     comment: "Title of the settings screen where the user chooses which shortcut buttons appear on Home."),
                              systemImage: "bolt")
                    }
                    .accessibilityHint(String(localized: "settings.quickActions.hint",
                                              defaultValue: "Choose which shortcut buttons appear on Home and in what order",
                                              comment: "VoiceOver hint for the Quick Actions settings row."))

                    Picker("Start Page", selection: Binding(
                        get: { settings.defaultStartPage },
                        set: { settings.defaultStartPage = $0 }
                    )) {
                        Text("Home").tag("home")
                        Text("Library").tag("library")
                        Text("Up Next").tag("upnext")
                    }
                    .accessibilityHint("The screen YourPods opens to on launch")
                    
                    // On the Mac the check is true too, and Mac surfaces use `.yourPodsGlass`.
                    if #available(iOS 26.0, *) {
                        // iOS 27 drops Clear Glass — Apple's Liquid Glass slider covers
                        // translucency there (`glassStyleOptions`). A Clear synced from an
                        // iOS 26 device shows as Glass and is never rewritten: the setter
                        // only runs when someone picks a row (`glassStyleSelection`).
                        Picker("Glass Style", selection: Binding(
                            get: {
                                glassStyleSelection(stored: settings.glassAppearance,
                                                    followsSystemTint: YourPodsGlassModifier.followsSystemTint)
                            },
                            set: { settings.glassAppearance = $0 }
                        )) {
                            ForEach(glassStyleOptions(followsSystemTint: YourPodsGlassModifier.followsSystemTint), id: \.self) { mode in
                                Text(mode.displayName).tag(mode)
                            }
                        }
                        // No `.accessibilityLabel` here: the Picker's title already names
                        // it, and an explicit label replaced the selected value, so VoiceOver
                        // read "Glass Style, Glass Style" and never the choice (measured on
                        // the iOS 26.5 and 27 simulators). "Start Page" above reads
                        // "Start Page, Home" because it has none.
                        // "adds extra brightness" was wrong: high-contrast glass
                        // applies a scheme-aware tint and a legibility scrim
                        // (`highContrastTint`, `legibilityScrimOpacity` in
                        // YourPodsGlass.swift) — it makes surfaces more
                        // opaque, not brighter, and in light mode the tint is
                        // black. Four translators independently flagged the
                        // English as describing the opposite of a contrast
                        // setting; they were reading it more carefully than
                        // anyone had in English.
                        // The hint named three options — "Clear", "High
                        // Contrast", "Classic" — that the picker does not have.
                        // The rows are Classic, Clear Glass, Glass and High
                        // Contrast Glass (GlassAppearance.allCases order), and
                        // the one it never mentioned, Glass, is the default
                        // (SettingsManager.glassAppearance:278). A VoiceOver
                        // user hears the hint and then the rows, so the names
                        // have to be the row names, in row order. iOS 27 shows three
                        // rows — Classic, Glass, High Contrast Glass — so it gets its
                        // own hint. Both arms stay literals: an all-literal ternary
                        // binds LocalizedStringKey and reaches the catalog.
                        .accessibilityHint(YourPodsGlassModifier.followsSystemTint ? "Choose how translucent surfaces appear. Classic is opaque, Glass follows the Liquid Glass setting in the Settings app, and High Contrast Glass adds a tint for legibility." : "Choose how translucent surfaces appear. Classic is opaque, Clear Glass is the most transparent, Glass is the default, and High Contrast Glass adds a tint for legibility.")
                        
                        // Opens the iOS Settings app.
                        #if os(iOS)
                        Button {
                            if let url = URL(string: UIApplication.openSettingsURLString) {
                                UIApplication.shared.open(url)
                            }
                        } label: {
                            Label("Accessibility Settings", systemImage: "accessibility")
                        }
                        .accessibilityLabel("Accessibility Settings")
                        .accessibilityHint("Opens system accessibility settings to enable Reduce Transparency or Increase Contrast")
                        #endif
                    }
                } header: {
                    Label("Appearance", systemImage: "paintbrush")
                } footer: {
                    // Separate `Text` literals, not `Text(cond ? "…" : "…")`, so each
                    // footer is its own bare literal that the catalog guard can see.
                    if YourPodsGlassModifier.followsSystemTint {
                        Text("Glass and High Contrast Glass follow the Liquid Glass setting in the Settings app, like the tab bar; High Contrast Glass adds a tint for legibility. Classic is opaque and ignores that setting. Use Accessibility Settings to force reduced transparency system-wide.")
                    } else if #available(iOS 26.0, *) {
                        #if os(macOS)
                        Text("Glass Style controls custom surfaces like the mini player and cards. System chrome (navigation bars, tabs) always follows the OS setting. Turn on Reduce Transparency in System Settings → Accessibility → Display to force reduced transparency system-wide.")
                        #else
                        Text("Glass Style controls custom surfaces like the mini player and cards. System chrome (navigation bars, tabs) always follows the OS setting. Use Accessibility Settings to force reduced transparency system-wide.")
                        #endif
                    }
                }

                // MARK: - Episode Swipe Actions
                Section {
                    Picker("Right Swipe", selection: Bindable(settings).episodeSwipeLeading) {
                        ForEach(EpisodeSwipeAction.allCases, id: \.self) { action in
                            Text(action.displayName).tag(action)
                        }
                    }
                    .accessibilityHint("Action when you swipe an episode row to the right")

                    Picker("Left Swipe", selection: Bindable(settings).episodeSwipeTrailing) {
                        ForEach(EpisodeSwipeAction.allCases, id: \.self) { action in
                            Text(action.displayName).tag(action)
                        }
                    }
                    .accessibilityHint("Action when you swipe an episode row to the left")
                } header: {
                    Label("Episode Swipe Actions", systemImage: "hand.draw")
                } footer: {
                    Text("Choose what swiping an episode row does. Applies to episode lists across the app.")
                }

                // MARK: - Storage
                Section {
                    NavigationLink {
                        DownloadsView()
                            .settingsBackBar()
                    } label: {
                        Label("Downloads", systemImage: "arrow.down.circle")
                    }

                    Picker("Storage Limit", selection: Binding(
                        get: { settings.downloadStorageLimitBytes },
                        set: { settings.downloadStorageLimitBytes = $0; downloadManager.enforceStorageLimit() }
                    )) {
                        ForEach(SettingsManager.downloadStorageLimitChoices, id: \.self) { bytes in
                            if bytes == 0 {
                                Text("Off").tag(bytes)
                            } else {
                                Text(verbatim: ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)).tag(bytes)
                            }
                        }
                    }
                } header: {
                    Label("Storage", systemImage: "internaldrive")
                }
                }
                
                if pane.shows(.playback) {
                // MARK: - Playback
                AutomaticSleepTimerSettingsSection(settings: settings)

                Section {
                    #if os(macOS)
                    Toggle(isOn: Binding(
                        get: { settings.macPauseDuringCalls },
                        set: { newValue in
                            settings.macPauseDuringCalls = newValue
                            MacAutomaticPause.updateCallsEnabled(newValue)
                        }
                    )) {
                        Text(String(localized: "mac.playback.pauseDuringCalls.title",
                                    defaultValue: "Pause during calls"))
                    }
                    .accessibilityLabel(String(localized: "mac.playback.pauseDuringCalls.title",
                                               defaultValue: "Pause during calls"))
                    .accessibilityHint(String(localized: "mac.playback.pauseDuringCalls.explanation",
                        defaultValue: "Pauses when your microphone is in use, including calls, Siri, and dictation. Resumes only if YourPods paused playback and you have not changed it."))
                    Text(String(localized: "mac.playback.pauseDuringCalls.explanation",
                        defaultValue: "Pauses when your microphone is in use, including calls, Siri, and dictation. Resumes only if YourPods paused playback and you have not changed it."))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    #endif

                    // The DEFAULT speed, used by any show with no per-podcast
                    // override — the same shape as Trim Silence below. An earlier
                    // build deleted this tier outright, which reset every show to 1.0×
                    // for anyone whose default was not 1.0×; that is the regression this
                    // row undoes. What that build got right and this keeps: the player's
                    // speed grid writes the PODCAST, never this value, so nudging one show
                    // still cannot move the rest. `PerPodcastSpeedResolutionTests`
                    // pins that write deleted, and it must stay deleted.
                    Picker(selection: Binding(
                        get: { settings.playbackSpeed },
                        set: { settings.playbackSpeed = $0 }
                    )) {
                        ForEach(AudioManager.availableRates, id: \.self) { rate in
                            Text(DurationFormatting.speed(Double(rate))).tag(Double(rate))
                        }
                    } label: {
                        Text(String(localized: "settings.playback.defaultSpeed",
                                    defaultValue: "Default Playback Speed",
                                    comment: "Title of the Settings picker choosing the playback speed used for podcasts that have no per-podcast speed of their own."))
                    }
                    .accessibilityLabel(String(localized: "a11y.settings.defaultPlaybackSpeed",
                                               defaultValue: "Default playback speed",
                                               comment: "VoiceOver label for the Settings picker that chooses the default playback speed."))
                    .accessibilityHint(String(localized: "a11y.settings.defaultPlaybackSpeed.hint",
                                              defaultValue: "Used by shows that do not have their own speed",
                                              comment: "VoiceOver hint explaining that the default playback speed applies only to podcasts without their own speed setting."))
                    
                    // Global defaults for both audio effects. A podcast's own
                    // override wins; nil there means inherit these.
                    Toggle("Trim Silence", isOn: Binding(
                        get: { settings.trimSilenceEnabled },
                        set: { settings.trimSilenceEnabled = $0 }
                    ))
                    .accessibilityLabel(String(localized: "a11y.settings.trimSilence",
                                               defaultValue: "Trim silence",
                                               comment: "VoiceOver label for the global Trim Silence switch in Settings."))

                    Toggle("Volume Boost", isOn: Binding(
                        get: { settings.volumeBoostEnabled },
                        set: { settings.volumeBoostEnabled = $0 }
                    ))
                    .accessibilityLabel(String(localized: "a11y.settings.volumeBoost",
                                               defaultValue: "Volume boost",
                                               comment: "VoiceOver label for the global Volume Boost switch in Settings."))

                    // Global defaults for the two speech effects,
                    // same tier as the pair above. The spoken value comes from
                    // `SettingStateAccessibility`: a catalog key passed as a literal
                    // binds LocalizedStringKey, which has no default, and the English
                    // table has no entry for these two keys, so VoiceOver said the key.
                    Toggle(isOn: Binding(
                        get: { settings.voiceBoostEnabled },
                        set: { settings.voiceBoostEnabled = $0 }
                    )) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(String(localized: "audio.voiceBoost.title", defaultValue: "Voice Boost",
                                        comment: "Name of the audio setting that makes speech clearer (cuts low rumble, lifts the speech band, gently evens out levels). Shown as a switch title in Settings and as a picker title in a podcast's settings. Keep it short."))
                            Text(String(localized: "audio.voiceBoost.explanation",
                                        defaultValue: "Makes voices clearer by cutting low rumble and gently lifting speech.",
                                        comment: "One-line explanation under the Voice Boost switch in Settings. 'Rumble' is low-frequency background noise (traffic, air conditioning, handling noise)."))
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }
                    .accessibilityLabel(String(localized: "audio.voiceBoost.a11y.label", defaultValue: "Voice boost",
                                               comment: "VoiceOver label for the global Voice Boost switch in Settings. Same feature name as 'audio.voiceBoost.title'."))
                    .accessibilityHint(String(localized: "audio.voiceBoost.a11y.hint",
                                              defaultValue: "Makes voices clearer. Used by shows that do not have their own setting.",
                                              comment: "VoiceOver hint for the global Voice Boost switch: what it does, and that a podcast's own setting overrides it."))
                    .accessibilityValue(SettingStateAccessibility.value(isOn: settings.voiceBoostEnabled))

                    Toggle(isOn: Binding(
                        get: { settings.normalizeLoudnessEnabled },
                        set: { settings.normalizeLoudnessEnabled = $0 }
                    )) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(String(localized: "audio.normalize.title", defaultValue: "Normalize Loudness",
                                        comment: "Name of the audio setting that keeps perceived loudness steady, so quiet and loud episodes (and quiet and loud parts of one episode) play at a similar level. Shown as a switch title in Settings and as a picker title in a podcast's settings. Keep it short."))
                            Text(String(localized: "audio.normalize.explanation",
                                        defaultValue: "Keeps the volume steady within and between episodes.",
                                        comment: "One-line explanation under the Normalize Loudness switch in Settings."))
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }
                    .accessibilityLabel(String(localized: "audio.normalize.a11y.label", defaultValue: "Normalize loudness",
                                               comment: "VoiceOver label for the global Normalize Loudness switch in Settings. Same feature name as 'audio.normalize.title'."))
                    .accessibilityHint(String(localized: "audio.normalize.a11y.hint",
                                              defaultValue: "Keeps the volume steady within and between episodes. Used by shows that do not have their own setting.",
                                              comment: "VoiceOver hint for the global Normalize Loudness switch: what it does, and that a podcast's own setting overrides it."))
                    .accessibilityValue(SettingStateAccessibility.value(isOn: settings.normalizeLoudnessEnabled))

                    SkipDurationPicker(
                        label: "Skip Forward",
                        seconds: Binding(
                            get: { settings.skipForwardSeconds },
                            set: { settings.skipForwardSeconds = $0 }
                        )
                    )
                    
                    SkipDurationPicker(
                        label: "Skip Back",
                        seconds: Binding(
                            get: { settings.skipBackwardSeconds },
                            set: { settings.skipBackwardSeconds = $0 }
                        )
                    )
                    
                    Stepper("Skip Intro: \(settings.skipIntroSeconds)s",
                            value: Binding(
                                get: { settings.skipIntroSeconds },
                                set: { settings.skipIntroSeconds = $0 }
                            ), in: 0...999, step: 5)
                    
                    Stepper("Skip Outro: \(settings.skipOutroSeconds)s",
                            value: Binding(
                                get: { settings.skipOutroSeconds },
                                set: { settings.skipOutroSeconds = $0 }
                            ), in: 0...999, step: 5)

                    // Sits under Skip Outro because the two are neighbours in meaning and
                    // constantly confused: Skip Outro stops the AUDIO early, this only
                    // decides when the episode COUNTS as finished. The footer below says so
                    // in as many words, which is where that distinction belongs — a label
                    // long enough to carry it would not fit a stepper row in German.
                    Stepper(value: Binding(
                                get: { settings.completionRemainingSeconds },
                                set: { settings.completionRemainingSeconds = $0 }
                            ), in: 0...999, step: 5) {
                        Text(Self.completionRemainingLabel(settings.completionRemainingSeconds))
                    }
                    .accessibilityLabel(String(localized: "a11y.settings.completionRemaining",
                                               defaultValue: "Mark played with time left",
                                               comment: "VoiceOver label for the Settings stepper that chooses how near the end of an episode counts as finished."))
                    .accessibilityValue(Self.completionRemainingSpokenValue(settings.completionRemainingSeconds))
                    .accessibilityHint(String(localized: "a11y.settings.completionRemaining.hint",
                                              defaultValue: "The episode keeps playing. This only decides when it counts as finished",
                                              comment: "VoiceOver hint clarifying that the setting does not stop playback early, unlike Skip Outro."))
                    
                    NavigationLink {
                        P3SettingsView()
                            .settingsBackBar()
                    } label: {
                        Label("P3", systemImage: "shield.checkered")
                    }
                } header: {
                    Label("Playback", systemImage: "play.circle")
                } footer: {
                    Text(String(localized: "settings.playback.footer",
                                defaultValue: "These apply to shows that don't have their own settings, including Skip Outro. To set one show, open it in Library → Listening Profile. Changing the speed from the player affects only what's playing right now. Mark Played doesn't touch the audio — the episode keeps playing, it just counts as finished sooner. To stop early instead, use Skip Outro.",
                                comment: "Footer for the Settings Playback section. Explains that the values above are defaults which a per-podcast setting overrides, that the player's speed control is temporary, and that the Mark Played stepper changes only when an episode counts as finished — it never stops or shortens playback. The arrow separates screen names in a navigation path."))
                }
                
                // MARK: - Headphone Controls
                Section {
                    Picker("Next Track", selection: Binding(
                        get: { settings.nextTrackAction },
                        set: {
                            settings.nextTrackAction = $0
                            playerManager.audioManager.nextTrackAction = $0
                        }
                    )) {
                        Text("Next Episode").tag(RemoteCommandAction.nextEpisode)
                        Text("Skip Forward").tag(RemoteCommandAction.skipForward)
                        Text("Skip Back").tag(RemoteCommandAction.skipBack)
                    }
                    
                    Picker("Previous Track", selection: Binding(
                        get: { settings.previousTrackAction },
                        set: {
                            settings.previousTrackAction = $0
                            playerManager.audioManager.previousTrackAction = $0
                        }
                    )) {
                        Text("Skip Back").tag(RemoteCommandAction.skipBack)
                        Text("Restart Episode").tag(RemoteCommandAction.previousEpisode)
                        Text("Next Episode").tag(RemoteCommandAction.nextEpisode)
                        Text("Skip Forward").tag(RemoteCommandAction.skipForward)
                    }
                } header: {
                    Label("Headphone Controls", systemImage: "headphones")
                } footer: {
                    #if os(macOS)
                    Text("Controls AirPods double/triple-tap and the previous/next media keys. Skip durations use your Playback settings above (\(settings.skipBackwardSeconds)s back, \(settings.skipForwardSeconds)s forward), unless a show has its own.")
                    #else
                    Text("Controls AirPods double/triple-tap and lock screen previous/next. Skip durations use your Playback settings above (\(settings.skipBackwardSeconds)s back, \(settings.skipForwardSeconds)s forward), unless a show has its own.")
                    #endif
                }
                }
                
                if pane.shows(.advanced) {
                // MARK: - Feed Cache
                Section {
                    VStack(alignment: .leading, spacing: 8) {
                        Text("Cache Duration: \(settings.feedCacheDurationHours) hours")
                            .accessibilityHidden(true)
                        Slider(
                            value: Binding(
                                get: { Double(settings.feedCacheDurationHours) },
                                set: { settings.feedCacheDurationHours = Int($0) }
                            ),
                            in: 1...48,
                            step: 1
                        )
                        .accessibilityLabel("Cache Duration: \(settings.feedCacheDurationHours) hours")
                    }
                    
                    Text("How long chapters and transcripts are kept before YourPods checks for a newer copy. A saved copy is still used when you're offline.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                } header: {
                    Label("Feed Cache", systemImage: "clock.arrow.circlepath")
                }
                }
                
                if pane.shows(.playback) {
                // MARK: - New Podcast Defaults
                Section {
                    Picker("AutoPilot Mode", selection: Binding(
                        get: { settings.defaultAutoQueueMode },
                        set: { settings.defaultAutoQueueMode = $0 }
                    )) {
                        ForEach(AutoQueueMode.allCases, id: \.self) { mode in
                            Text(mode.displayName).tag(mode)
                        }
                    }
                    
                    Toggle("Auto-Download New Episodes", isOn: Binding(
                        get: { settings.defaultAutoDownload },
                        set: { settings.defaultAutoDownload = $0 }
                    ))
                    
                    #if os(iOS)
                    Picker("Download Network", selection: Binding(
                        get: { settings.autoDownloadNetworkPolicy },
                        set: { settings.autoDownloadNetworkPolicy = $0 }
                    )) {
                        ForEach(AutoDownloadNetworkPolicy.allCases, id: \.self) { policy in
                            Text(policy.displayName).tag(policy)
                        }
                    }
                    Text("Applies to automatic downloads. A download you start on cellular asks first.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    #endif
                    Picker("Download Cleanup", selection: Binding(
                        get: { settings.defaultDownloadCleanupPolicy },
                        set: { settings.defaultDownloadCleanupPolicy = $0 }
                    )) {
                        ForEach(DownloadCleanupPolicy.allCases, id: \.self) { policy in
                            Text(policy.displayName).tag(policy)
                        }
                    }
                    
                    Toggle("Archive on Complete", isOn: Binding(
                        get: { settings.defaultArchiveOnComplete },
                        set: { settings.defaultArchiveOnComplete = $0 }
                    ))
                    .accessibilityHint(String(localized: "settings.archiveOnComplete.hint",
                                              defaultValue: "Hides an episode when it plays to the end.",
                                              comment: "VoiceOver hint for the Archive on Complete switch, in Settings and in a show's settings. It explains what archiving means here: the episode is hidden from lists once it has played to the end."))
                    
                    Toggle("Auto-Hide Old Episodes", isOn: Binding(
                        get: { settings.autoHideOldEpisodes },
                        set: { settings.autoHideOldEpisodes = $0 }
                    ))
                    .accessibilityLabel("Auto-Hide Old Episodes")
                    .accessibilityHint("When enabled, hides all but the most recent episodes when you subscribe to a new podcast")
                    
                    if settings.autoHideOldEpisodes {
                        Picker("Keep Recent Episodes", selection: Binding(
                            get: { settings.autoHideKeepRecentCount },
                            set: { settings.autoHideKeepRecentCount = $0 }
                        )) {
                            // `Text(_:)` over a `FormatStyle` result binds the
                            // non-localizing overload, so a bare count never
                            // enters the catalog — and `.formatted()` renders
                            // the digits in the user's locale, which a
                            // `verbatim:` literal would not.
                            Text(1.formatted()).tag(1)
                            Text(3.formatted()).tag(3)
                            Text(5.formatted()).tag(5)
                            Text(10.formatted()).tag(10)
                            Text(25.formatted()).tag(25)
                        }
                        .accessibilityLabel("Keep Recent Episodes")
                        .accessibilityHint("Choose how many of the most recent episodes to keep visible when auto-hiding")
                    }
                } header: {
                    Label("New Podcast Defaults", systemImage: "star")
                } footer: {
                    if settings.autoHideOldEpisodes {
                        Text("When adding a new podcast, hide all but the \(settings.autoHideKeepRecentCount) most recent episodes. Unhide anytime via Show Hidden in the podcast detail.")
                    }
                }
                }
                
                if pane.shows(.advanced) {
                // MARK: - Feed Management
                Section {
                    Toggle("Auto-Hide Unplayed Episodes", isOn: Binding(
                        get: { settings.autoHideUnplayedEnabled },
                        set: { newValue in
                            settings.autoHideUnplayedEnabled = newValue
                            if newValue {
                                // First-run: show progress sheet and sweep with callback
                                autoHideFirstRunCount = 0
                                autoHideFirstRunComplete = false
                                autoHideProgressTitle = ""
                                autoHideProgressIndex = 0
                                autoHideProgressTotal = podcastManager.subscriptions.count
                                showAutoHideFirstRun = true
                                
                                Task { @MainActor in
                                    let count = await podcastManager.autoHideUnplayedEpisodes(
                                        settingsManager: settings,
                                        downloadManager: downloadManager,
                                        progressCallback: { title, index, total in
                                            autoHideProgressTitle = title
                                            autoHideProgressIndex = index
                                            autoHideProgressTotal = total
                                        }
                                    )
                                    autoHideFirstRunCount = count
                                    autoHideFirstRunComplete = true
                                }
                            }
                        }
                    ))
                    .accessibilityLabel("Auto-Hide Unplayed Episodes")
                    .accessibilityHint("Automatically hide older episodes you have never played")
                    
                    if settings.autoHideUnplayedEnabled {
                        Picker("Hide After", selection: Binding(
                            get: { settings.autoHideUnplayedDays },
                            set: { settings.autoHideUnplayedDays = $0 }
                        )) {
                            Text("7 days").tag(7)
                            Text("14 days").tag(14)
                            Text("30 days").tag(30)
                            Text("60 days").tag(60)
                            Text("90 days").tag(90)
                        }
                        .accessibilityLabel("Hide After")
                        .accessibilityHint("Unplayed episodes published longer ago than this will be automatically hidden")
                    }
                    
                    RecentlyUpdatedSettingsLink()
                } header: {
                    Label("Feed Management", systemImage: "tray.full")
                } footer: {
                    if settings.autoHideUnplayedEnabled {
                        // "unplayed for more than N days" described a rule the
                        // app does not implement — it reads as time since you
                        // last played something. The sweep tests the episode's
                        // PUBLICATION date against the cutoff
                        // (PodcastManager.swift:752-761: `pubDate < cutoff`,
                        // with `!isPlayed` and `listenedSeconds == 0`), which
                        // is what the per-podcast string next to it already
                        // said. Two translators noticed the app described one
                        // feature two different ways.
                        Text("Unplayed episodes published more than \(settings.autoHideUnplayedDays) days ago will be automatically hidden on each sync. Hidden episodes can always be restored from the podcast detail.")
                    }
                }
                
                // MARK: - Auto-Hide Log
                // Shown whenever it has entries, not only with the switch on: a show's own days hide episodes with it off.
                do {
                    let log = podcastManager.loadAutoHideLog()
                    if !log.isEmpty {
                        Section {
                            ForEach(log.sorted(by: { $0.value.count > $1.value.count }), id: \.key) { podcastUrl, entry in
                                HStack {
                                    VStack(alignment: .leading, spacing: 2) {
                                        Text(podcastManager.subscriptions.first(where: { $0.url == podcastUrl })?.title ?? podcastUrl)
                                            .font(.subheadline)
                                            .lineLimit(1)
                                        Text("\(entry.count) auto-hidden")
                                            .font(.caption)
                                            .foregroundStyle(.secondary)
                                    }
                                    Spacer()
                                    Button("Undo All") {
                                        podcastManager.undoAutoHide(forPodcastUrl: podcastUrl)
                                    }
                                    .font(.caption)
                                    .buttonStyle(.bordered)
                                    .accessibilityHint("Unhide all \(entry.count) auto-hidden episodes for this podcast")
                                }
                            }
                        } header: {
                            Label("Auto-Hidden Episodes", systemImage: "eye.slash.circle")
                        } footer: {
                            #if os(macOS)
                            Text("Log entries expire after 30 days. Use Undo All to restore hidden episodes.")
                            #else
                            Text("Log entries expire after 30 days. Tap Undo All to restore hidden episodes.")
                            #endif
                        }
                    }
                }
                }
                
                if pane.shows(.playback) {
                // MARK: - Queue Management
                Section {
                    Picker("On Queue Removal", selection: Binding(
                        get: { settings.queueRemovalAction },
                        set: { settings.queueRemovalAction = $0 }
                    )) {
                        Text("Just Remove").tag(QueueRemovalAction.removeOnly)
                        Text("Remove & Mark Played").tag(QueueRemovalAction.removeAndMarkPlayed)
                        Text("Always Ask").tag(QueueRemovalAction.ask)
                    }
                } header: {
                    Label("Queue Management", systemImage: "list.bullet")
                } footer: {
                    Text("Choose what happens when you remove an episode from the Up Next queue.")
                }

                // MARK: - Finished Episodes in Playlists
                // Local on every tier; synced as a Pro setting. A Picker reads its label, then the chosen option, to VoiceOver.
                Section {
                    Picker(selection: Binding(
                        get: { settings.playlistSkipFinished },
                        set: { settings.playlistSkipFinished = $0 }
                    )) {
                        Text(String(localized: "settings.playlists.finishedEpisodes.playAgain", defaultValue: "Play Again",
                                    comment: "Option in the 'Finished Episodes in Playlists' picker (the default): playing or adding a playlist marks its finished episodes as unplayed and puts them in the queue again. Short picker row; the same sense as the 'Replay' button.")).tag(false)
                        Text(String(localized: "settings.playlists.finishedEpisodes.skip", defaultValue: "Skip",
                                    comment: "Option in the 'Finished Episodes in Playlists' picker: playing or adding a playlist leaves its finished episodes out. Short picker row: an infinitive or noun, not a button command.")).tag(true)
                    } label: {
                        Text(String(localized: "settings.playlists.finishedEpisodes", defaultValue: "Finished Episodes in Playlists",
                                    comment: "Settings picker label: what playing or adding a playlist does with the episodes in it that were already played to the end. 'Playlist' is the list the listener builds; 'finished' means played, as in 'Mark as Played'."))
                    }
                } footer: {
                    Text(settings.playlistSkipFinished
                         ? String(localized: "settings.playlists.finishedEpisodes.footer.skip",
                                  defaultValue: "Playing or adding a playlist leaves finished episodes out.",
                                  comment: "Footer under the 'Finished Episodes in Playlists' picker when Skip is chosen. 'Finished' means played, as in 'Mark as Played'.")
                         : String(localized: "settings.playlists.finishedEpisodes.footer.playAgain",
                                  defaultValue: "Playing or adding a playlist marks its finished episodes as unplayed and queues them.",
                                  comment: "Footer under the 'Finished Episodes in Playlists' picker when Play Again is chosen. 'Unplayed' as in 'Mark as Unplayed'; 'queues them' means puts them in the Up Next queue."))
                }
                }
                
                if pane.shows(.advanced) {
                // MARK: - Search Provider
                Section {
                    Picker("Provider", selection: Binding(
                        get: { settings.searchProvider },
                        set: { settings.searchProvider = $0 }
                    )) {
                        Text("Apple Podcasts (iTunes)").tag(SearchProvider.itunes)
                        Text("Podcast Index").tag(SearchProvider.podcastIndex)
                    }
                    
                    Toggle(String(localized: "topShows.showInSearch", defaultValue: "Show Top Shows in Add Podcasts",
                                  comment: "Settings toggle to show Top Shows on the Add Podcasts screen."), isOn: Binding(
                        get: { settings.showTopShowsInSearch },
                        set: { settings.showTopShowsInSearch = $0 }
                    ))

                    if settings.searchProvider == .podcastIndex {
                        TextField("API Key", text: Binding(
                            get: { settings.podcastIndexApiKey ?? "" },
                            set: { settings.podcastIndexApiKey = $0.isEmpty ? nil : $0 }
                        ))
                        #if os(iOS)
                        .textInputAutocapitalization(.never)
                        #endif
                        .autocorrectionDisabled()
                        
                        RevealableSecureField(label: "API Secret", text: Binding(
                            get: { settings.podcastIndexApiSecret ?? "" },
                            set: { settings.podcastIndexApiSecret = $0.isEmpty ? nil : $0 }
                        ))
                        .textContentType(.password)
                        
                        if let apiKeysURL = URL(string: "https://api.podcastindex.org") {
                            Link("Get API Keys", destination: apiKeysURL)
                                .font(.caption)
                        }
                    }
                } header: {
                    Label("Search Provider", systemImage: "magnifyingglass")
                }
                }
                
                #if os(iOS)
                if pane.shows(.devices) {
                // MARK: - Apple Watch
                Section {
                    Toggle("Sync to Apple Watch", isOn: Binding(
                        get: { settings.watchSyncEnabled },
                        set: { settings.watchSyncEnabled = $0 }
                    ))
                    
                    if settings.watchSyncEnabled {
                        Stepper("Podcasts to Sync: \(settings.watchSyncPodcastLimit)",
                                value: Binding(
                                    get: { settings.watchSyncPodcastLimit },
                                    set: { settings.watchSyncPodcastLimit = $0 }
                                ), in: 1...20)
                        
                        Picker("Position Sync Interval", selection: Binding(
                            get: { settings.watchPositionSyncInterval },
                            set: { settings.watchPositionSyncInterval = $0 }
                        )) {
                            Text("10 seconds").tag(10)
                            Text("15 seconds").tag(15)
                            Text("30 seconds").tag(30)
                            Text("1 minute").tag(60)
                            Text("2 minutes").tag(120)
                        }
                        
                        Toggle("Wi-Fi Only Downloads", isOn: Binding(
                            get: { settings.watchDownloadWiFiOnly },
                            set: { settings.watchDownloadWiFiOnly = $0 }
                        ))
                    }
                } header: {
                    Label("Apple Watch", systemImage: "applewatch")
                } footer: {
                    Text("Wi-Fi Only Downloads saves watch battery by avoiding cellular radio for episode downloads.")
                }

                // MARK: - CarPlay
                Section {
                    NavigationLink {
                        CarPlayControlsSettingsView()
                    } label: {
                        Label(String(localized: "settings.carplay.layout", defaultValue: "CarPlay",
                                     comment: "Title of the settings screen where the user chooses which three controls appear on CarPlay's Now Playing screen and in what order."),
                              systemImage: "car.fill")
                    }
                    .accessibilityHint(String(localized: "settings.carplay.layout.hint",
                                              defaultValue: "Choose which three controls appear in the car and in what order",
                                              comment: "VoiceOver hint for the CarPlay layout settings row."))
                }
                }
                #endif
                
                if pane.shows(.notifications) {
                // MARK: - Background Refresh
                Section {
                    Toggle("Background Refresh", isOn: Binding(
                        get: { settings.backgroundRefreshEnabled },
                        set: { settings.backgroundRefreshEnabled = $0 }
                    ))
                    
                    if settings.backgroundRefreshEnabled {
                        Picker("Interval", selection: Binding(
                            get: { settings.backgroundRefreshInterval },
                            set: { settings.backgroundRefreshInterval = $0 }
                        )) {
                            Text("15 minutes").tag(15)
                            Text("30 minutes").tag(30)
                            Text("1 hour").tag(60)
                            Text("2 hours").tag(120)
                            Text("4 hours").tag(240)
                        }
                        
                        Toggle("New Episode Notifications", isOn: Binding(
                            get: { settings.newEpisodeNotificationsEnabled },
                            set: { newValue in
                                if newValue {
                                    // Temporarily enable so toggle stays "on" while dialog shows.
                                    // Revert on Cancel.
                                    settings.newEpisodeNotificationsEnabled = true
                                    showNotificationModePrompt = true
                                } else {
                                    settings.newEpisodeNotificationsEnabled = false
                                }
                            }
                        ))
                        .accessibilityLabel("New Episode Notifications")
                        .accessibilityHint("Get notified when new episodes are found during background refresh")

                        #if os(macOS)
                        if settings.newEpisodeNotificationsEnabled {
                            MacNotificationPermissionRow(notificationsOn: settings.newEpisodeNotificationsEnabled)
                        }
                        #endif
                        
                        Toggle("App Badge", isOn: Binding(
                            get: { settings.appBadgeEnabled },
                            set: { newValue in
                                settings.appBadgeEnabled = newValue
                                if newValue {
                                    // iOS: the app-icon badge API requires notification authorization.
                                    // The Mac's Dock tile needs none (`DockTileBadgeCenter`).
                                    Task {
                                        #if os(iOS)
                                        _ = await NewEpisodeNotificationService.shared.requestPermissionIfNeeded()
                                        #endif
                                        await BadgeService.shared.updateBadgeCount()
                                    }
                                } else {
                                    // Clear badge immediately when disabled
                                    Task {
                                        await BadgeService.shared.updateBadgeCount()
                                    }
                                }
                            }
                        ))
                        .accessibilityLabel("App Badge")
                        #if os(iOS)
                        .accessibilityHint("Show unplayed episode count on the app icon")
                        #else
                        .accessibilityHint("Show unplayed episode count on the Dock icon")
                        #endif
                    }
                } header: {
                    Label("Background Refresh", systemImage: "arrow.clockwise")
                } footer: {
                    #if os(iOS)
                    if settings.backgroundRefreshEnabled {
                        if settings.newEpisodeNotificationsEnabled && settings.appBadgeEnabled {
                            Text("Notifications and badges are 100% local — nothing is sent to any server. Enable notifications per podcast in Library → Podcast → Listening Profile → Notifications.")
                        } else if settings.newEpisodeNotificationsEnabled {
                            Text("Notifications are 100% local — nothing is sent to any server. Enable per podcast in Library → Podcast → Listening Profile → Notifications.")
                        } else if settings.appBadgeEnabled {
                            Text("The app icon shows the number of unplayed episodes across all your subscriptions.")
                        }
                    }
                    #else
                    VStack(alignment: .leading, spacing: 4) {
                        Text("Background refresh runs only while YourPods is open.")
                        if settings.backgroundRefreshEnabled {
                            if settings.newEpisodeNotificationsEnabled && settings.appBadgeEnabled {
                                Text("Notifications and badges are 100% local — nothing is sent to any server. Enable notifications per podcast in Library → Podcast → Listening Profile → Notifications.")
                            } else if settings.newEpisodeNotificationsEnabled {
                                Text("Notifications are 100% local — nothing is sent to any server. Enable per podcast in Library → Podcast → Listening Profile → Notifications.")
                            } else if settings.appBadgeEnabled {
                                Text("The Dock icon shows the number of unplayed episodes across all your subscriptions.")
                            }
                        }
                    }
                    #endif
                }
                // "All Podcasts" / "Let Me Choose", shared with the Library's notifications tip.
                .notificationModePrompt(isPresented: $showNotificationModePrompt)
                }
                
                if pane.shows(.ultra) {
                // MARK: - YourPods Ultra: one pane, the web's order, behind the store's flag only
                // Ultra accounts only: the store's flag is the whole gate, and this block is each section's one call site.
                if ultraStore?.isEnabled == true {
                    UltraAllowanceSettingsSection()
                    UltraSourceSettingsSection()
                    UltraUnlockSettingsSection()
                    UltraGaugeSettingsSection()
                    UltraTopicSettingsSection()
                    // Last, as on the web.
                    UltraHistorySettingsSection(purger: playerManager.ultraHistoryPurger)
                }
                }

                if pane.shows(.syncAndAccount) {
                // MARK: - Data
                Section {
                    Button {
                        exportOPML()
                    } label: {
                        Label("Export OPML", systemImage: "square.and.arrow.up")
                    }
                    .disabled(isExportingOPML)
                    
                    Button {
                        isImportingPodcasts = true
                    } label: {
                        Label("Import Podcasts", systemImage: "square.and.arrow.down")
                    }
                } header: {
                    Label("Data", systemImage: "externaldrive")
                } footer: {
                    if let profileName = settings.activeProfile?.name {
                        Text("Exporting and importing for profile: \(profileName)")
                    }
                }

                // MARK: - Notes
                Section {
                    TextField("Vault Name", text: Binding(
                        get: { settings.obsidianVaultName },
                        set: { settings.obsidianVaultName = $0 }
                    ))
                    #if os(iOS)
                    .textInputAutocapitalization(.never)
                    #endif
                    .autocorrectionDisabled()

                    Picker("Export Mode", selection: Binding(
                        get: { settings.obsidianExportMode },
                        set: { settings.obsidianExportMode = $0 }
                    )) {
                        Text("Per Episode").tag(ObsidianExportMode.perEpisode)
                        Text("Daily Note (Advanced URI)").tag(ObsidianExportMode.dailyNote)
                        Text("Share Sheet").tag(ObsidianExportMode.shareSheet)
                    }

                    if settings.activeProfile?.profileType == .gpodder {
                        TextField("Nextcloud Folder", text: Binding(
                            get: { settings.nextcloudNotesFolder },
                            set: { settings.nextcloudNotesFolder = $0 }
                        ))
                        #if os(iOS)
                        .textInputAutocapitalization(.never)
                        #endif
                        .autocorrectionDisabled()

                        Picker("Nextcloud Mode", selection: Binding(
                            get: { settings.nextcloudNotesMode },
                            set: { settings.nextcloudNotesMode = $0 }
                        )) {
                            Text("WebDAV").tag(NextcloudNotesMode.webdav)
                            Text("Notes App API").tag(NextcloudNotesMode.notesApi)
                        }

                        Toggle("Auto-Sync Notes", isOn: Binding(
                            get: { settings.nextcloudNotesSyncEnabled },
                            set: { settings.nextcloudNotesSyncEnabled = $0 }
                        ))
                    }

                    ExportFolderSettingsRow()
                } header: {
                    Label("Notes", systemImage: "note.text")
                } footer: {
                    VStack(alignment: .leading, spacing: 12) {
                        if settings.activeProfile?.profileType == .gpodder {
                            Text("Obsidian vault name for one-tap export. \"Daily Note\" mode requires the Advanced URI plugin in Obsidian.\n\nNextcloud: \"Notes App API\" syncs notes into the Nextcloud Notes app (requires the Notes app on your server). \"WebDAV\" writes .md files to the folder path above.\n\nAuto-sync pushes notes on each sync cycle when enabled.")
                        } else {
                            Text("Set your Obsidian vault name to enable export. \"Per Episode\" creates one note per episode. \"Daily Note\" appends to today's daily note (requires the Advanced URI plugin). \"Share Sheet\" lets you save .md files anywhere.\n\nTo sync notes to Nextcloud, connect a Nextcloud account in Manage Profiles.")
                        }
                        Text(ExportFolderSettingsRow.footer)
                    }
                }
                }
                
                if pane.shows(.general) {
                // MARK: - Siri & Shortcuts
                Section {
                    NavigationLink {
                        SiriShortcutsSettingsView()
                            .settingsBackBar()
                    } label: {
                        Label("Siri & Shortcuts", systemImage: "mic.circle")
                    }
                    .accessibilityLabel("Siri and Shortcuts")
                    .accessibilityHint("Voice commands and Shortcuts app actions")
                }
                }

                if pane.shows(.translation) {
                    TranslationSettingsSection()
                }

                if pane.shows(.about) {
                // MARK: - About
                Section {
                    HStack {
                        Text("Version")
                        Spacer()
                        Text(Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "1.0.0")
                            .foregroundStyle(.secondary)
                    }
                    HStack {
                        Text("Build")
                        Spacer()
                        Text(Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "1")
                            .foregroundStyle(.secondary)
                    }
                    GetStartedSettingsRow()
                    Toggle(String(localized: "settings.tips.show", defaultValue: "Show Tips",
                                  comment: "Toggle in Settings, About section: turns the short in-app tips about features on or off. Tips are brief hints that appear near the feature they explain. A row label: an action, no full stop."),
                           isOn: Binding(
                        get: { settings.tipsEnabled },
                        set: { TipsCenter.shared.setTipsEnabled($0) }
                    ))
                    .accessibilityHint(String(localized: "a11y.settings.tips.show.hint", defaultValue: "Short tips about features appear now and then, at most one a day.",
                                              comment: "VoiceOver hint of the 'Show Tips' switch in Settings: what having tips on means. Use the same word for tips as the switch. A full sentence with a full stop."))
                    Button {
                        TipsCenter.shared.requestHistoryReset()
                        AccessibilityNotification.Announcement(Self.tipsFooter).post()
                    } label: {
                        Text(String(localized: "settings.tips.showAgain", defaultValue: "Show Tips Again",
                                    comment: "Button in Settings, About section: lets tips the listener has already seen or closed appear again. A row label: an action, no full stop."))
                    }
                    .accessibilityHint(String(localized: "a11y.settings.tips.showAgain.hint", defaultValue: "Lets tips you’ve already seen or closed appear again.",
                                              comment: "VoiceOver hint of the 'Show Tips Again' button in Settings: what activating it does. Use the same word for tips as the button. A full sentence with a full stop."))
                } header: {
                    Label("About", systemImage: "info.circle")
                } footer: {
                    Text(Self.tipsFooter)
                }

                // MARK: - Language & Translation
                //
                // Visible in every locale, English included: one code path and
                // one test rather than two, and the permanent home of the
                // report action. The first-run sheet is shown once; this is
                // where a user goes looking afterwards.
                Section {
                    HStack {
                        Text("Language")
                        Spacer()
                        Text(Self.currentLanguageName)
                            .foregroundStyle(.secondary)
                    }
                    .accessibilityElement(children: .combine)

                    #if os(iOS)
                    Button {
                        if let url = URL(string: UIApplication.openSettingsURLString) {
                            UIApplication.shared.open(url)
                        }
                    } label: {
                        Label("Change Language", systemImage: "globe")
                    }
                    .accessibilityHint("Opens this app's settings, where iOS lets you pick its language")
                    #else
                    Text("To change the app's language, open System Settings → General → Language & Region → Applications.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    #endif

                    Link(destination: AppURLs.support) {
                        Label("Report a translation issue", systemImage: "exclamationmark.bubble")
                    }
                    .accessibilityHint("Opens the support page in your browser")
                } header: {
                    Label("Language & Translation", systemImage: "character.bubble")
                } footer: {
                    Text("YourPods is written in English. We use AI as part of the development process to translate it into other languages, so some wording might be a bit off.")
                }
                }
            }
            .formStyle(.grouped)
            .miniPlayerScrollInset()
            // Its own stack is the Settings tab or a Mac tab, titled Settings; pushed from the iPhone and iPad category
            // list, it is titled by its category.
            .navigationTitle(embedsNavigationStack ? Text("Settings") : Text(pane.title))
            // Every pane and tab shares this root, and the model asks at most once a minute.
            .task { await ultraOfferModel?.settingsAppeared() }
            #if os(iOS)
            .onChange(of: ultraStore?.isEnabled) { _, enabled in if enabled != true, pane == .ultra { dismiss() } }
            #endif
            .sheet(isPresented: $showProfileSelection) {
                ProfileSelectionView()
                    .environment(settings)
                    .environment(podcastManager)
                    .environment(playerManager)
                    .environment(downloadManager)
                    .environment(subscriptionManager)
                    .environment(entitlements)
                    // From here AboutSyncView leads to DataTransparencyView, whose Ultra ratings row reads the store.
                    .environment(\.ultraStore, ultraStore)
                    .environment(\.savedListLibrary, savedListLibrary)
            }

            .fileExport(url: $opmlExportURL)
            #if os(iOS)
            // The source screen, so paste, the per-app steps and the Shortcut stay reachable after onboarding.
            .sheet(isPresented: $isImportingPodcasts, onDismiss: {
                if showLibraryAfterReview {
                    showLibraryAfterReview = false
                    navigationState.switchToLibrary()
                    return
                }
                guard let name = pendingSearch else { return }
                pendingSearch = nil
                navigationState.searchForPodcast(named: name)
            }) {
                if let podcastImporter {
                    ImportSourceView(importer: podcastImporter, presentation: .sheet,
                                     onSearch: { query in
                                         pendingSearch = .some(query)
                                         isImportingPodcasts = false
                                     },
                                     onAdded: {
                                         showLibraryAfterReview = true
                                         isImportingPodcasts = false
                                     })
                }
            }
            #else
            // The Mac's Settings is its own window, so it keeps the panel and the review opens in the main window.
            .fileImporter(
                isPresented: $isImportingPodcasts,
                allowedContentTypes: ImportSourceView.fileTypes,
                allowsMultipleSelection: false
            ) { result in
                handleImportFile(result)
            }
            #endif
            .sheet(isPresented: $showAutoHideFirstRun) {
                AutoHideProgressSheet(
                    isComplete: autoHideFirstRunComplete,
                    currentPodcastTitle: autoHideProgressTitle,
                    currentIndex: autoHideProgressIndex,
                    totalPodcasts: autoHideProgressTotal,
                    hiddenCount: autoHideFirstRunCount
                )
            }
        }
    }
    
    private func exportOPML() {
        isExportingOPML = true
        opmlExportURL = OPMLTransfer.writeExportFile(podcastManager: podcastManager, settings: settings)
        isExportingOPML = false
    }

    #if os(macOS)
    private func handleImportFile(_ result: Result<[URL], Error>) {
        guard case .success(let urls) = result, let url = urls.first else { return }
        Task { await podcastImporter?.openFile(at: url) }
    }
    #endif
}

// MARK: - Share Sheet

#if os(iOS)
struct ShareSheet: UIViewControllerRepresentable {
    let url: URL
    
    func makeUIViewController(context: Context) -> UIActivityViewController {
        UIActivityViewController(activityItems: [url], applicationActivities: nil)
    }
    
    func updateUIViewController(_ uiViewController: UIActivityViewController, context: Context) { }
}
#endif

// MARK: - Skip Duration Picker

/// Picker for skip forward/backward duration with SF Symbol-supported presets and a custom option.
private struct SkipDurationPicker: View {
    let label: String
    @Binding var seconds: Int
    
    /// The SF Symbol-supported skip durations.
    private static let presets = [5, 10, 15, 30, 45, 60, 75, 90]
    
    /// Whether the current value is a preset or custom.
    private var isCustom: Bool {
        !Self.presets.contains(seconds)
    }
    
    /// Picker selection: the preset value, or -1 for custom.
    private var pickerValue: Int {
        isCustom ? -1 : seconds
    }
    
    @State private var customText: String = ""
    @State private var showingCustom: Bool = false
    
    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Picker(label, selection: Binding(
                get: { pickerValue },
                set: { newValue in
                    if newValue == -1 {
                        customText = "\(seconds)"
                        showingCustom = true
                    } else {
                        seconds = newValue
                        showingCustom = false
                    }
                }
            )) {
                ForEach(Self.presets, id: \.self) { value in
                    Text(String(localized: "format.seconds.short",
                                defaultValue: "\(value)s",
                                comment: "A duration in seconds, abbreviated for a compact picker row — English uses a bare 's'. German writes 'Sek.', French 's'. Argument 1 is the number of seconds."))
                        .tag(value)
                }
                // Two whole strings rather than "Custom" plus an optional
                // suffix: the assembled form gave a translator the word
                // "Custom" and a parenthesised fragment with no way to see
                // that they belong to one picker row.
                Text(isCustom
                     ? String(localized: "settings.skip.customWithValue",
                              defaultValue: "Custom (\(seconds)s)",
                              comment: "Picker row for a user-entered skip duration, showing the current value — 'Custom (12s)'. Argument 1 is the number of seconds.")
                     : String(localized: "settings.skip.custom",
                              defaultValue: "Custom",
                              comment: "Picker row that lets the user type their own skip duration instead of choosing a preset."))
                    .tag(-1)
            }
            
            if showingCustom || isCustom {
                HStack {
                    TextField("Seconds", text: Binding(
                        get: { customText.isEmpty && isCustom ? "\(seconds)" : customText },
                        set: { customText = $0 }
                    ))
                    #if os(iOS)
                    .keyboardType(.numberPad)
                    #endif
                    .textFieldStyle(.roundedBorder)
                    .frame(width: 80)
                    
                    Button(String(localized: "settings.skip.set",
                                  defaultValue: "Set",
                                  comment: "Button that applies the number typed into the adjacent seconds field. An IMPERATIVE VERB meaning 'apply this value'.")) {
                        if let val = Int(customText), val > 0 {
                            seconds = min(val, 300)
                        }
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.small)
                }
            }
        }
    }
}

private struct RecentlyUpdatedSettingsLink: View {
    static let title = LocalizedStringResource(
        "settings.recentEpisodes.title", defaultValue: "Recently Updated",
        comment: "Title of the settings page for Recently Updated episode limits."
    )

    var body: some View {
        NavigationLink {
            RecentlyUpdatedLimitsSettingsView()
                .settingsBackBar()
        } label: {
            Label(String(localized: Self.title), systemImage: "clock")
        }
    }
}

struct RecentlyUpdatedLimitsSettingsView: View {
    @Environment(SettingsManager.self) private var settings

    var body: some View {
        @Bindable var settings = settings
        Form {
            Picker(String(localized: "settings.recentEpisodes.total",
                          defaultValue: "Total episodes",
                          comment: "Picker label for the total Recently Updated episode limit."),
                   selection: $settings.recentlyUpdatedLimit) {
                ForEach(RecentlyUpdatedFilter.Preferences.totalChoices, id: \.self) { count in
                    Text(count.formatted()).tag(count)
                }
            }
            .accessibilityHint(String(localized: "settings.recentEpisodes.total.hint",
                                      defaultValue: "Maximum episodes shown in Recently Updated on Home",
                                      comment: "VoiceOver hint for the total picker."))

            Picker(String(localized: "settings.recentEpisodes.perPodcast",
                          defaultValue: "Episodes per podcast",
                          comment: "Picker label for the default Recently Updated limit per podcast."),
                   selection: $settings.recentlyUpdatedPerPodcastLimit) {
                ForEach(RecentlyUpdatedFilter.Preferences.perPodcastChoices, id: \.self) { count in
                    Text(count.formatted()).tag(count)
                }
            }
            .accessibilityHint(String(localized: "settings.recentEpisodes.perPodcast.hint",
                                      defaultValue: "Default maximum from each podcast in Recently Updated",
                                      comment: "VoiceOver hint for the default per-podcast picker."))
        }
        #if os(macOS)
        .formStyle(.grouped)
        #endif
        .navigationTitle(String(localized: RecentlyUpdatedSettingsLink.title))
        .inlineNavigationBarTitle()
    }
}

extension View {
    /// A screen pushed from Settings. On the Mac it brings its own Back bar: the Settings window's toolbar
    /// belongs to its tabs, and the back button SwiftUI put there drew off-centre in a box and never went
    /// back. The iPhone and iPad keep the system back button.
    @ViewBuilder
    func settingsBackBar() -> some View {
        #if os(macOS)
        modifier(MacSettingsBackBar())
        #else
        self
        #endif
    }
}

#if os(macOS)
/// The Back bar `settingsBackBar()` puts above a pushed Settings screen. `dismiss()` pops the push.
private struct MacSettingsBackBar: ViewModifier {
    @Environment(\.dismiss) private var dismiss

    func body(content: Content) -> some View {
        content
            .navigationBarBackButtonHidden(true)
            .safeAreaInset(edge: .top, spacing: 0) {
                HStack {
                    Button {
                        dismiss()
                    } label: {
                        Label { Text(SyncSetupCopy.back) } icon: { Image(systemName: "chevron.left") }
                    }
                    .buttonStyle(.borderless)
                    .keyboardShortcut("[", modifiers: .command)
                    Spacer()
                }
                .padding(.horizontal)
                .padding(.vertical, 8)
                .background(.bar)
            }
    }
}
#endif

#if os(macOS)
/// Notifications on the Mac. macOS asks once, and a Don't Allow there stands until it is changed in System
/// Settings, so the pane links there.
enum MacNotificationPermission {
    /// System Settings › Notifications, at this app's row.
    static func settingsURL(bundleID: String) -> URL? {
        URL(string: "x-apple.systempreferences:com.apple.Notifications-Settings.extension?id=\(bundleID)")
    }

    /// Whether to say that macOS has notifications off: only when the listener wants them.
    static func showsDeniedNote(status: UNAuthorizationStatus, notificationsOn: Bool) -> Bool {
        notificationsOn && status == .denied
    }
}

/// Under New Episode Notifications: whether macOS will show them, and the way to System Settings to change it.
/// The status is read again when the app comes back to the front, so returning from System Settings updates it.
private struct MacNotificationPermissionRow: View {
    @Environment(\.openURL) private var openURL
    let notificationsOn: Bool
    @State private var status: UNAuthorizationStatus = .notDetermined

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            if MacNotificationPermission.showsDeniedNote(status: status, notificationsOn: notificationsOn) {
                Label(String(localized: "settings.notifications.denied",
                             defaultValue: "Notifications for YourPods are turned off in System Settings.",
                             comment: "Mac Settings, under New Episode Notifications, when macOS has notifications off for the app. 'System Settings' is Apple's app: use its name in your language."),
                      systemImage: "bell.slash")
                    .foregroundStyle(.secondary)
            }
            Button(String(localized: "menuBar.loginOpenSettings", defaultValue: "Open System Settings")) {
                guard let id = Bundle.main.bundleIdentifier,
                      let url = MacNotificationPermission.settingsURL(bundleID: id) else { return }
                openURL(url)
            }
            .accessibilityHint(String(localized: "settings.notifications.openHint",
                                      defaultValue: "Opens Notifications in System Settings, where you can allow YourPods to notify you.",
                                      comment: "Mac Settings VoiceOver hint for Open System Settings under New Episode Notifications. Use Apple's own names for System Settings and its Notifications pane."))
        }
        .task { await refresh() }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)
            .receive(on: DispatchQueue.main)) { _ in
            Task { await refresh() }
        }
    }

    private func refresh() async {
        status = await UNUserNotificationCenter.current().notificationSettings().authorizationStatus
    }
}
#endif

/// A `NavigationStack` around `content` when `enabled`, and `content` alone when the caller already supplies a stack.
private struct OptionalNavigationStack<Content: View>: View {
    let enabled: Bool
    @ViewBuilder let content: Content

    var body: some View {
        if enabled {
            NavigationStack { content }
        } else {
            content
        }
    }
}
