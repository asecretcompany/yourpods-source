import SwiftUI
import SwiftData

/// Listening Profile — per-podcast settings sheet. Port of podcast_settings_sheet.dart.
struct PodcastSettingsSheet: View {
    @Bindable var podcast: Podcast
    @Environment(\.dismiss) private var dismiss
    @Environment(\.modelContext) private var modelContext
    @Environment(\.ultraStore) private var ultraStore
    // Optional on purpose: a sheet on macOS inherits nothing, and a missing object read as a non-optional traps. The
    // presenter passes it; a sheet without one shows the switch as off, the answer with no global default to ask.
    @Environment(SettingsManager.self) private var settings: SettingsManager?
    
    @State private var feedUsername = ""
    @State private var feedPassword = ""
    @State private var credentialsSaved = false
    
    /// The skip distances offered for one show: those with a numbered SF Symbol, as in Settings → Playback.
    static let skipDistancePresets = [5, 10, 15, 30, 45, 60, 75, 90]

    /// A skip picker's rows: "Global Setting" (nil), then the presets, with `current` slotted in order when it is a valid
    /// distance that is not a preset (set on the web, which takes any whole number of seconds), so the row is never blank
    /// and the value is kept until the listener picks another. An invalid value is not offered.
    static func skipDistanceOptions(current: Int?) -> [Int?] {
        var distances = skipDistancePresets
        if let current, PodcastSettings.validSkipDistance.contains(current), !distances.contains(current) {
            distances.append(current)
            distances.sort()
        }
        return [nil] + distances
    }

    /// The rows of one skip picker, tagged with the optional distance they select.
    @ViewBuilder
    private func skipDistanceRows(current: Int?) -> some View {
        ForEach(Self.skipDistanceOptions(current: current), id: \.self) { seconds in
            if let seconds {
                Text(String(localized: "format.seconds.short",
                            defaultValue: "\(seconds)s",
                            comment: "A duration in seconds, abbreviated for a compact picker row — English uses a bare 's'. German writes 'Sek.', French 's'. Argument 1 is the number of seconds."))
                    .tag(Int?.some(seconds))
            } else {
                Text("Global Setting").tag(Int?.none)
            }
        }
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    Picker("Mode", selection: Binding<AutoQueueMode?>(
                        get: { podcast.effectiveSettings.autoQueueMode },
                        set: { podcast.effectiveSettings.autoQueueMode = $0 }
                    )) {
                        Text("Global Setting").tag(AutoQueueMode?.none)
                        ForEach(AutoQueueMode.allCases, id: \.self) { mode in
                            Text(mode.displayName).tag(AutoQueueMode?.some(mode))
                        }
                    }
                } header: {
                    Text("AutoPilot")
                } footer: {
                    if let mode = podcast.effectiveSettings.autoQueueMode {
                        Text(mode.subtitle)
                    } else {
                        Text("Uses your global AutoPilot setting from Settings.")
                    }
                }
                
                Section {
                    Stepper(
                        "Skip Intro: \(podcast.effectiveSettings.skipIntroSeconds ?? 0)s",
                        value: Binding(
                            get: { podcast.effectiveSettings.skipIntroSeconds ?? 0 },
                            set: { podcast.effectiveSettings.skipIntroSeconds = $0 > 0 ? $0 : nil }
                        ),
                        in: 0...999,
                        step: 5
                    )
                    
                    Stepper(
                        "Skip Outro: \(podcast.effectiveSettings.skipOutroSeconds ?? 0)s",
                        value: Binding(
                            get: { podcast.effectiveSettings.skipOutroSeconds ?? 0 },
                            set: { podcast.effectiveSettings.skipOutroSeconds = $0 > 0 ? $0 : nil }
                        ),
                        in: 0...999,
                        step: 5
                    )
                    
                    // Speed lives here. This replaces a
                    // read-only row that rendered the override only when one
                    // already existed — and nothing in the app could create one,
                    // so it never rendered at all.
                    //
                    // `nil` is worded "Global Setting", the SAME label as this
                    // sheet's other pickers. It was once worded "Default"
                    // instead, because speed had no global tier and the label would
                    // have promised a setting the user could not find. A later
                    // build restored that tier — Settings → Playback → Default Playback
                    // Speed — so the label is honest now, and matching the siblings
                    // matters: two words for one concept in one sheet reads as two
                    // concepts. Reusing the existing string also keeps all five
                    // translations already in the catalog.
                    Picker("Speed", selection: Binding<Double?>(
                        get: { podcast.effectiveSettings.playbackSpeed },
                        set: {
                            podcast.effectiveSettings.playbackSpeed = $0
                            if $0 != nil { TipsCenter.shared.featureUsed(.perShowSpeed) }
                        }
                    )) {
                        Text("Global Setting").tag(Double?.none)
                        ForEach(AudioManager.availableRates, id: \.self) { rate in
                            Text(DurationFormatting.speed(Double(rate)))
                                .tag(Double?.some(Double(rate)))
                        }
                    }
                    .accessibilityLabel(String(localized: "a11y.podcastSettings.speed",
                                               defaultValue: "Playback speed for this podcast",
                                               comment: "VoiceOver label for the per-podcast playback-speed picker in a podcast's settings sheet."))

                    // How far skip forward and skip back move for this show, on every
                    // surface. "Global Setting" is nil (Settings → Playback's distances); choosing it again sends an
                    // explicit null, so the server forgets the override too.
                    Picker("Skip Forward", selection: Binding<Int?>(
                        get: { podcast.effectiveSettings.skipForwardSeconds },
                        set: {
                            podcast.effectiveSettings.skipForwardSeconds = $0
                            if $0 != nil { TipsCenter.shared.featureUsed(.perShowSkipDistance) }
                        }
                    )) {
                        skipDistanceRows(current: podcast.effectiveSettings.skipForwardSeconds)
                    }
                    .accessibilityLabel(String(localized: "a11y.podcastSettings.skipForward",
                                               defaultValue: "Skip-forward distance for this podcast",
                                               comment: "VoiceOver label for the per-podcast skip-forward distance picker in a podcast's settings sheet: how many seconds Skip Forward jumps for this podcast."))

                    Picker("Skip Back", selection: Binding<Int?>(
                        get: { podcast.effectiveSettings.skipBackwardSeconds },
                        set: {
                            podcast.effectiveSettings.skipBackwardSeconds = $0
                            if $0 != nil { TipsCenter.shared.featureUsed(.perShowSkipDistance) }
                        }
                    )) {
                        skipDistanceRows(current: podcast.effectiveSettings.skipBackwardSeconds)
                    }
                    .accessibilityLabel(String(localized: "a11y.podcastSettings.skipBackward",
                                               defaultValue: "Skip-back distance for this podcast",
                                               comment: "VoiceOver label for the per-podcast skip-back distance picker in a podcast's settings sheet: how many seconds Skip Back jumps for this podcast."))

                    // Trim Silence and Volume Boost are tri-state, and here
                    // "Global Setting" IS the honest label — unlike speed, both
                    // of these genuinely have a global tier behind them
                    // (`SettingsManager.trimSilenceEnabled` / `.volumeBoostEnabled`).
                    Picker("Trim Silence", selection: Binding<Bool?>(
                        get: { podcast.effectiveSettings.trimSilence },
                        set: {
                            podcast.effectiveSettings.trimSilence = $0
                            if $0 != nil { TipsCenter.shared.featureUsed(.perShowSoundOption) }
                        }
                    )) {
                        Text("Global Setting").tag(Bool?.none)
                        Text(String(localized: "settings.toggle.on", defaultValue: "On",
                                    comment: "Picker option meaning this setting is enabled for this podcast, shown next to 'Off' and 'Default'. The STATE of a switch, not the preposition."))
                            .tag(Bool?.some(true))
                        Text(String(localized: "settings.toggle.off", defaultValue: "Off",
                                    comment: "Picker option meaning this setting is disabled for this podcast, shown next to 'On' and 'Default'. The STATE of a switch, not the preposition."))
                            .tag(Bool?.some(false))
                    }
                    .accessibilityLabel(String(localized: "a11y.podcastSettings.trimSilence",
                                               defaultValue: "Trim silence for this podcast",
                                               comment: "VoiceOver label for the per-podcast Trim Silence picker in a podcast's settings sheet."))

                    Picker("Volume Boost", selection: Binding<Bool?>(
                        get: { podcast.effectiveSettings.volumeBoost },
                        set: {
                            podcast.effectiveSettings.volumeBoost = $0
                            if $0 != nil { TipsCenter.shared.featureUsed(.perShowSoundOption) }
                        }
                    )) {
                        Text("Global Setting").tag(Bool?.none)
                        Text(String(localized: "settings.toggle.on", defaultValue: "On",
                                    comment: "Picker option meaning this setting is enabled for this podcast, shown next to 'Off' and 'Default'. The STATE of a switch, not the preposition."))
                            .tag(Bool?.some(true))
                        Text(String(localized: "settings.toggle.off", defaultValue: "Off",
                                    comment: "Picker option meaning this setting is disabled for this podcast, shown next to 'On' and 'Default'. The STATE of a switch, not the preposition."))
                            .tag(Bool?.some(false))
                    }
                    .accessibilityLabel(String(localized: "a11y.podcastSettings.volumeBoost",
                                               defaultValue: "Volume boost for this podcast",
                                               comment: "VoiceOver label for the per-podcast Volume Boost picker in a podcast's settings sheet."))

                    // Tri-state like the pair above: "Global Setting"
                    // is nil (inherit Settings → Playback), and choosing it again
                    // sends an explicit null so the server forgets the override.
                    // The spoken value comes from `SettingStateAccessibility` — the same
                    // three words as the rows — so VoiceOver reads what the picker shows.
                    Picker(String(localized: "audio.voiceBoost.title", defaultValue: "Voice Boost",
                                  comment: "Name of the audio setting that makes speech clearer (cuts low rumble, lifts the speech band, gently evens out levels). Shown as a switch title in Settings and as a picker title in a podcast's settings. Keep it short."),
                           selection: Binding<Bool?>(
                        get: { podcast.effectiveSettings.voiceBoost },
                        set: { podcast.effectiveSettings.voiceBoost = $0 }
                    )) {
                        Text(String(localized: "Global Setting")).tag(Bool?.none)
                        Text(String(localized: "settings.toggle.on", defaultValue: "On",
                                    comment: "Picker option meaning this setting is enabled for this podcast, shown next to 'Off' and 'Default'. The STATE of a switch, not the preposition."))
                            .tag(Bool?.some(true))
                        Text(String(localized: "settings.toggle.off", defaultValue: "Off",
                                    comment: "Picker option meaning this setting is disabled for this podcast, shown next to 'On' and 'Default'. The STATE of a switch, not the preposition."))
                            .tag(Bool?.some(false))
                    }
                    .accessibilityLabel(String(localized: "audio.voiceBoost.a11y.podcastLabel",
                                               defaultValue: "Voice boost for this podcast",
                                               comment: "VoiceOver label for the per-podcast Voice Boost picker in a podcast's settings sheet."))
                    .accessibilityHint(String(localized: "audio.voiceBoost.a11y.podcastHint",
                                              defaultValue: "Choose On or Off for this podcast, or Global Setting to use your default.",
                                              comment: "VoiceOver hint for the per-podcast Voice Boost picker. 'On', 'Off' and 'Global Setting' are the picker's three rows — use exactly the same words as those rows ('settings.toggle.on', 'settings.toggle.off', 'Global Setting')."))
                    .accessibilityValue(SettingStateAccessibility.value(override: podcast.effectiveSettings.voiceBoost))

                    Picker(String(localized: "audio.normalize.title", defaultValue: "Normalize Loudness",
                                  comment: "Name of the audio setting that keeps perceived loudness steady, so quiet and loud episodes (and quiet and loud parts of one episode) play at a similar level. Shown as a switch title in Settings and as a picker title in a podcast's settings. Keep it short."),
                           selection: Binding<Bool?>(
                        get: { podcast.effectiveSettings.normalizeLoudness },
                        set: { podcast.effectiveSettings.normalizeLoudness = $0 }
                    )) {
                        Text(String(localized: "Global Setting")).tag(Bool?.none)
                        Text(String(localized: "settings.toggle.on", defaultValue: "On",
                                    comment: "Picker option meaning this setting is enabled for this podcast, shown next to 'Off' and 'Default'. The STATE of a switch, not the preposition."))
                            .tag(Bool?.some(true))
                        Text(String(localized: "settings.toggle.off", defaultValue: "Off",
                                    comment: "Picker option meaning this setting is disabled for this podcast, shown next to 'On' and 'Default'. The STATE of a switch, not the preposition."))
                            .tag(Bool?.some(false))
                    }
                    .accessibilityLabel(String(localized: "audio.normalize.a11y.podcastLabel",
                                               defaultValue: "Normalize loudness for this podcast",
                                               comment: "VoiceOver label for the per-podcast Normalize Loudness picker in a podcast's settings sheet."))
                    .accessibilityHint(String(localized: "audio.normalize.a11y.podcastHint",
                                              defaultValue: "Choose On or Off for this podcast, or Global Setting to use your default.",
                                              comment: "VoiceOver hint for the per-podcast Normalize Loudness picker. 'On', 'Off' and 'Global Setting' are the picker's three rows — use exactly the same words as those rows ('settings.toggle.on', 'settings.toggle.off', 'Global Setting')."))
                    .accessibilityValue(SettingStateAccessibility.value(override: podcast.effectiveSettings.normalizeLoudness))
                } header: {
                    Text("Playback")
                } footer: {
                    VStack(alignment: .leading, spacing: 6) {
                        Text(String(localized: "podcastSettings.playback.speedFooter",
                                    defaultValue: "Every episode of this show plays at this speed. Default is normal speed.",
                                    comment: "Footer under the per-podcast Playback section explaining what the speed picker does. 'Default' matches the picker's first row."))
                        Text(String(localized: "podcastSettings.playback.audioFooter",
                                    defaultValue: "Trim Silence shortens long pauses. Volume Boost evens out quiet and loud speech.",
                                    comment: "Footer under the per-podcast Playback section explaining the Trim Silence and Volume Boost pickers. Use the same wording for both feature names as their own keys."))
                        Text(String(localized: "audio.voiceBoost.podcastFooter",
                                    defaultValue: "Voice Boost makes voices clearer.",
                                    comment: "Footer line under a podcast's Playback settings explaining the Voice Boost picker. Use the same feature name as 'audio.voiceBoost.title'."))
                        Text(String(localized: "audio.normalize.podcastFooter",
                                    defaultValue: "Normalize Loudness keeps the volume steady within and between episodes.",
                                    comment: "Footer line under a podcast's Playback settings explaining the Normalize Loudness picker. Use the same feature name as 'audio.normalize.title'."))
                    }
                }
                
                Section("Auto-Download") {
                    // Tri-state like Trim Silence: nil follows Settings → "Auto-Download New
                    // Episodes" (`SettingsManager.defaultAutoDownload`), which is what the
                    // downloader does with it. A Toggle showed nil as Off while it downloaded.
                    Picker("Download New Episodes", selection: Binding<Bool?>(
                        get: { podcast.effectiveSettings.autoDownloadNewEpisodes },
                        set: { podcast.effectiveSettings.autoDownloadNewEpisodes = $0 }
                    )) {
                        Text("Global Setting").tag(Bool?.none)
                        Text(String(localized: "settings.toggle.on", defaultValue: "On",
                                    comment: "Picker option meaning this setting is enabled for this podcast, shown next to 'Off' and 'Default'. The STATE of a switch, not the preposition."))
                            .tag(Bool?.some(true))
                        Text(String(localized: "settings.toggle.off", defaultValue: "Off",
                                    comment: "Picker option meaning this setting is disabled for this podcast, shown next to 'On' and 'Default'. The STATE of a switch, not the preposition."))
                            .tag(Bool?.some(false))
                    }

                    Picker("Download Cleanup", selection: Binding<DownloadCleanupPolicy?>(
                        get: { podcast.effectiveSettings.downloadCleanupPolicy },
                        set: { podcast.effectiveSettings.downloadCleanupPolicy = $0 }
                    )) {
                        Text("Default").tag(DownloadCleanupPolicy?.none)
                        ForEach(DownloadCleanupPolicy.allCases, id: \.self) { policy in
                            Text(policy.displayName).tag(DownloadCleanupPolicy?.some(policy))
                        }
                    }
                    
                    if podcast.effectiveSettings.downloadCleanupPolicy != nil {
                        Button("Reset to Default", role: .destructive) {
                            podcast.effectiveSettings.downloadCleanupPolicy = nil
                        }
                        .font(.caption)
                    }
                }
                
                Section("Completion") {
                    Toggle("Archive on Complete", isOn: Binding(
                        get: { podcast.effectiveSettings.resolvedArchiveOnComplete(globalDefault: settings?.defaultArchiveOnComplete) },
                        set: { podcast.effectiveSettings.archiveOnComplete = $0 }
                    ))
                    .accessibilityHint(String(localized: "settings.archiveOnComplete.hint",
                                              defaultValue: "Hides an episode when it plays to the end.",
                                              comment: "VoiceOver hint for the Archive on Complete switch, in Settings and in a show's settings. It explains what archiving means here: the episode is hidden from lists once it has played to the end."))
                }
                
                Section {
                    Picker("P3", selection: Binding<Bool?>(
                        get: { podcast.effectiveSettings.privacyMode },
                        set: { podcast.effectiveSettings.privacyMode = $0 }
                    )) {
                        Text("Global Setting").tag(Bool?.none)
                        Text(String(localized: "settings.toggle.on",
                                    defaultValue: "On",
                                    comment: "Picker option meaning this setting is enabled for this podcast, shown next to 'Off' and 'Default'. The STATE of a switch, not the preposition."))
                            .tag(Bool?.some(true))
                        Text(String(localized: "settings.toggle.off",
                                    defaultValue: "Off",
                                    comment: "Picker option meaning this setting is disabled for this podcast, shown next to 'On' and 'Default'. The STATE of a switch, not the preposition."))
                            .tag(Bool?.some(false))
                    }
                    .accessibilityLabel("Privacy Preserving Playback")
                } header: {
                    Label("Privacy", systemImage: "shield.checkered")
                } footer: {
                    Text("Privacy Preserving Playback. Overrides your global P3 setting for this podcast. When on, tracking redirects are removed from episode URLs.")
                }
                
                Section {
                    Toggle("New Episode Notifications", isOn: Binding(
                        get: { podcast.effectiveSettings.notificationsEnabled ?? false },
                        set: { podcast.effectiveSettings.notificationsEnabled = $0 ? true : nil }
                    ))
                    .accessibilityLabel("New Episode Notifications")
                    .accessibilityHint("When on, you'll be notified when new episodes are found during background refresh")
                } header: {
                    Label("Notifications", systemImage: "bell.badge")
                } footer: {
                    Text("Get a local notification when new episodes are discovered. Requires notifications to be enabled in Settings → Background Refresh.")
                }
                
                Section {
                    Picker("Auto-Hide Duration", selection: Binding<Int?>(
                        get: { podcast.effectiveSettings.autoHideUnplayedDays },
                        set: { podcast.effectiveSettings.autoHideUnplayedDays = $0 }
                    )) {
                        Text("Use Global Default").tag(Int?.none)
                        Text("Disabled").tag(Int?.some(0))
                        Text("7 days").tag(Int?.some(7))
                        Text("14 days").tag(Int?.some(14))
                        Text("30 days").tag(Int?.some(30))
                        Text("90 days").tag(Int?.some(90))
                    }
                    .accessibilityLabel("Auto-Hide Duration Override")
                    .accessibilityHint("Override the global auto-hide threshold for this podcast")
                } header: {
                    Label("Auto-Hide", systemImage: "eye.slash")
                } footer: {
                    if let days = podcast.effectiveSettings.autoHideUnplayedDays {
                        if days == 0 {
                            Text("Auto-hide is disabled for this podcast, even if enabled globally.")
                        } else {
                            Text("Unplayed episodes older than \(days) days will be auto-hidden for this podcast.")
                        }
                    } else {
                        Text("Uses your global auto-hide setting from Settings → Feed Management.")
                    }
                }
                
                if let settings {
                    Section {
                        RecentlyUpdatedPodcastLimitPicker(feedURL: podcast.url, settings: settings)
                    }
                }

                // Feed Credentials (only for protected feeds)
                if podcast.requiresAuth {
                    Section {
                        TextField("Username", text: $feedUsername)
                            #if os(iOS)
                            .textContentType(.username)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                            #endif
                        
                        RevealableSecureField(label: "Password", text: $feedPassword)
                            .textContentType(.password)
                        
                        Button {
                            saveCredentials()
                        } label: {
                            Label("Save Credentials", systemImage: "key.fill")
                        }
                        .disabled(feedUsername.isEmpty || feedPassword.isEmpty)
                        
                        if credentialsSaved {
                            Label("Credentials updated", systemImage: "checkmark.circle.fill")
                                .foregroundStyle(.green)
                                .font(.caption)
                        }
                    } header: {
                        Label("Feed Credentials", systemImage: "lock.fill")
                    } footer: {
                        VStack(alignment: .leading) {
                            Text("Credentials are stored securely in your device's Keychain and are never synced to any server.")
                            #if os(iOS)
                            // The Watch copies this login to download episodes while Sync to Apple Watch is on.
                            if settings?.watchSyncEnabled == true {
                                Text(String(localized: "podcastSettings.credentials.watchFooter", defaultValue: "Your Apple Watch also uses this login to download episodes.",
                                            comment: "Footer under a protected podcast's login fields, shown while Sync to Apple Watch is on."))
                            }
                            #endif
                        }
                    }
                }
                
                // Ultra accounts only: which transcript and which chapters open first for this podcast. The store's flag is the whole gate and
                // this is the section's one call site. A Mac sheet inherits nothing, so the presenter seeds the key (`UltraSheetInjectionTests`).
                // A `Podcast` model is always a library podcast.
                // The follow control is the section's first row, handed in so the section stays store-free; it is drawn only while the
                // library still holds the podcast (the check is the store's, taken at the draw).
                if ultraStore?.isEnabled == true {
                    UltraPodcastSettingsSection(settings: $podcast.effectiveSettings) {
                        if ultraStore?.isInLibrary(feedUrl: podcast.url) == true {
                            UltraFollowControl(feedUrl: podcast.url)
                        }
                    }
                }

                Section {
                    Button("Reset to Defaults", role: .destructive) {
                        podcast.effectiveSettings = PodcastSettings()
                        settings?.setRecentlyUpdatedLimitOverride(nil, for: podcast.url)
                    }
                }
            }
            .navigationTitle("Listening Profile")
            #if os(iOS)
            .inlineNavigationBarTitle()
            #endif
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    AdaptiveToolbarButton("Done", systemImage: "checkmark", semantic: .confirm) {
                        modelContext.guardedSave(storeURL: YourPodsApp.modelStoreURL())
                        dismiss()
                    }
                }
            }
            .onAppear {
                // Pre-populate username from model (password stays blank for security)
                feedUsername = podcast.feedUsername ?? ""
            }
            // Ultra accounts only: this one podcast's feed read (whether it is followed, whether Ultra can process it). Keyed on the
            // store's answer too, so in Ultra-only mode a read withheld until the lists landed runs once they name the podcast.
            // The URL is read only for an Ultra account and a live model: a sync can delete the show while the sheet is open.
            .task(id: "\(ultraStore?.isEnabled == true)|\(ultraStore?.isEnabled == true && podcast.modelContext != nil && !podcast.isDeleted && ultraStore?.mayLookUpFeed(feedUrl: podcast.url) == true)") {
                // The task reruns when a sync deletes the show (its key turns false): never read the model's URL then.
                guard podcast.modelContext != nil, !podcast.isDeleted else { return }
                guard let store = ultraStore, store.isEnabled else { return }
                await store.loadFeed(feedUrl: podcast.url, fresh: false)
            }
        }
        // Opening a show's settings is the use a tip about them waits for. A discrete appearance, never a playback tick.
        .onAppear { TipsCenter.shared.featureUsed(.podcastSettingsOpened) }
    }
    
    private func saveCredentials() {
        KeychainHelper.shared.saveFeedCredentials(
            username: feedUsername,
            password: feedPassword,
            forPodcastUrl: podcast.url
        )
        podcast.feedUsername = feedUsername
        credentialsSaved = true
        Task {
            try? await Task.sleep(for: .seconds(3))
            credentialsSaved = false
        }
    }
}

private struct RecentlyUpdatedPodcastLimitPicker: View {
    let feedURL: String
    let settings: SettingsManager

    var body: some View {
        Picker(String(localized: "settings.recentEpisodes.podcastOverride",
                      defaultValue: "Recently Updated limit",
                      comment: "Picker label in a podcast’s Listening Profile for this feed’s Recently Updated limit."),
               selection: Binding<Int?>(
                get: { settings.recentlyUpdatedLimitOverride(for: feedURL) },
                set: { settings.setRecentlyUpdatedLimitOverride($0, for: feedURL) }
               )) {
            Text(String(localized: "settings.recentEpisodes.inherit",
                        defaultValue: "Use default (currently \(settings.recentlyUpdatedPerPodcastLimit))",
                        comment: "Picker option that follows the shared Episodes per podcast setting. The integer is the current default."))
                .tag(Int?.none)
            ForEach(RecentlyUpdatedFilter.Preferences.perPodcastChoices, id: \.self) { count in
                Text(count.formatted()).tag(Int?.some(count))
            }
        }
    }
}
