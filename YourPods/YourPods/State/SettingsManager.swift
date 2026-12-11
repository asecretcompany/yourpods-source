import Foundation
import os
#if os(macOS)
import YourPodsMenuBarKit
#endif

/// Global app settings.
///
/// All properties are computed (backed by UserDefaults), so we use manual
/// `access(keyPath:)` / `withMutation(keyPath:)` calls to make `@Observable`
/// track them correctly. Without this, SwiftUI Pickers and Toggles revert
/// immediately because the observation framework never sees the mutations.
@Observable
final class SettingsManager: Sendable {
    private static let logger = Logger(subsystem: "com.yourpods", category: "SettingsManager")
    // Concurrency-safety: a `let` that is never reassigned. UserDefaults is documented as safe to use from any thread, and
    // every setting is a computed property over it (the one memo, `tipShowingLedgerMemo`, sits behind its own lock).
    @ObservationIgnored private nonisolated(unsafe) let defaults: UserDefaults
    /// The Firebase UID signed in now (`FirebaseAuthProvider.currentUserID`), which `activeSyncAccount` reads.
    @ObservationIgnored private let firebaseUID: @Sendable () -> String?
    /// This build's marketing version, which completing onboarding writes as `whatsNewLastSeenVersion` on a fresh install.
    @ObservationIgnored private let marketingVersion: String

    /// - Parameters:
    ///   - firebaseUID: the Firebase UID signed in now. The app passes `FirebaseAuthProvider().currentUserID`; the default
    ///     answers nil, so a test never reads the simulator's real session (an active YourPods profile then has no account
    ///     key, and its Pro sync state is neither claimed nor pushed: `activeSyncAccount`).
    ///   - marketingVersion: this build's marketing version; the default is the bundle's (`bundleMarketingVersion`).
    init(defaults: UserDefaults = .standard, firebaseUID: @escaping @Sendable () -> String? = { nil },
         marketingVersion: String = SettingsManager.bundleMarketingVersion) {
        self.defaults = defaults
        self.firebaseUID = firebaseUID
        self.marketingVersion = marketingVersion
    }

    #if os(macOS)
    /// Mac-local microphone-use preference; absent values enable automatic pause.
    var macPauseDuringCalls: Bool {
        get {
            access(keyPath: \.macPauseDuringCalls)
            return MacAutomaticPausePolicy.callsEnabled(persisted:
                defaults.object(forKey: MacAutomaticPausePolicy.callsPreferenceKey) as? Bool)
        }
        set {
            withMutation(keyPath: \.macPauseDuringCalls) {
                defaults.set(newValue, forKey: MacAutomaticPausePolicy.callsPreferenceKey)
            }
        }
    }

    /// Pure snapshot consumed by the existing presentation source. No synced keys are added.
    var menuBarSettings: AppSettings {
        var snapshot = menuBarAppearance
        snapshot.hotKeyChord = menuBarHotKeyChord
        snapshot.launchAtLogin = menuBarLaunchAtLogin
        return snapshot
    }

    var menuBarAppearance: AppSettings {
        get {
            access(keyPath: \.menuBarAppearance)
            return MenuBarAppearancePreferences.decode(defaults.string(forKey: "menuBarAppearance"))
        }
        set {
            let encoded = MenuBarAppearancePreferences.encode(newValue)
            guard defaults.string(forKey: "menuBarAppearance") != encoded else { return }
            withMutation(keyPath: \.menuBarAppearance) { defaults.set(encoded, forKey: "menuBarAppearance") }
        }
    }

    var menuBarDiscoverySeen: Bool {
        get {
            access(keyPath: \.menuBarDiscoverySeen)
            return defaults.bool(forKey: "menuBarDiscoverySeen")
        }
        set {
            guard newValue != menuBarDiscoverySeen else { return }
            withMutation(keyPath: \.menuBarDiscoverySeen) { defaults.set(newValue, forKey: "menuBarDiscoverySeen") }
        }
    }

    /// Local Menu Bar preferences. They are never part of the synced settings profile.
    var menuBarHotKeyChord: HotKeyChord {
        get {
            access(keyPath: \.menuBarHotKeyChord)
            return HotKeySettings.decode(defaults.string(forKey: "menuBarHotKeyChord")) ?? .default
        }
        set {
            guard newValue.rejection == nil else { return }
            withMutation(keyPath: \.menuBarHotKeyChord) {
                defaults.set(HotKeySettings.encode(newValue), forKey: "menuBarHotKeyChord")
            }
        }
    }

    var menuBarLaunchAtLogin: Bool {
        get {
            access(keyPath: \.menuBarLaunchAtLogin)
            return defaults.bool(forKey: "menuBarLaunchAtLogin")
        }
        set {
            withMutation(keyPath: \.menuBarLaunchAtLogin) {
                defaults.set(newValue, forKey: "menuBarLaunchAtLogin")
            }
        }
    }
    #endif
    
    // MARK: - Playback Settings
    
    var playbackSpeed: Double {
        get {
            access(keyPath: \.playbackSpeed)
            return defaults.double(forKey: "playbackSpeed").nonZero ?? 1.0
        }
        set {
            withMutation(keyPath: \.playbackSpeed) {
                defaults.set(newValue, forKey: "playbackSpeed")
            }
        }
    }
    
    var skipIntroSeconds: Int {
        get {
            access(keyPath: \.skipIntroSeconds)
            return defaults.integer(forKey: "skipIntroSeconds")
        }
        set {
            withMutation(keyPath: \.skipIntroSeconds) {
                defaults.set(newValue, forKey: "skipIntroSeconds")
            }
        }
    }
    
    var skipOutroSeconds: Int {
        get {
            access(keyPath: \.skipOutroSeconds)
            return defaults.integer(forKey: "skipOutroSeconds")
        }
        set {
            withMutation(keyPath: \.skipOutroSeconds) {
                defaults.set(newValue, forKey: "skipOutroSeconds")
            }
        }
    }
    
    /// How near the end of an episode counts as finished, in seconds. `0` turns the clause off.
    ///
    /// The third clause of `EpisodeCompletionRule.effectiveCompletionThreshold`, alongside the
    /// 95% cap and the per-show Skip Outro — combined with `min`, so the most generous of the
    /// three wins. Deliberately global: Skip Outro is already the per-show control, and a
    /// second per-show tier for the same idea would be two ways to say one thing.
    ///
    /// Read through `object(forKey:) as? Int ?? 60`, **not** `integer(forKey:)`, and the
    /// difference is behavioural rather than stylistic. The two neighbours above can use
    /// `integer(forKey:)` because their default and their "off" value are both `0`, so
    /// conflating an absent key with a stored zero costs them nothing. Here the two differ:
    /// `0` means the clause is off, absent means 60. `integer(forKey:)` would read a user's
    /// deliberate "off" back as the default on the next launch — silently, and only for the
    /// users who changed it.
    var completionRemainingSeconds: Int {
        get {
            access(keyPath: \.completionRemainingSeconds)
            return defaults.object(forKey: "completionRemainingSeconds") as? Int
                ?? EpisodeCompletionRule.defaultCompletionRemainingSeconds
        }
        set {
            withMutation(keyPath: \.completionRemainingSeconds) {
                defaults.set(newValue, forKey: "completionRemainingSeconds")
            }
        }
    }
    
    var skipForwardSeconds: Int {
        get {
            access(keyPath: \.skipForwardSeconds)
            return defaults.object(forKey: "skipForwardSeconds") as? Int ?? 30
        }
        set {
            withMutation(keyPath: \.skipForwardSeconds) {
                defaults.set(newValue, forKey: "skipForwardSeconds")
            }
        }
    }
    
    var skipBackwardSeconds: Int {
        get {
            access(keyPath: \.skipBackwardSeconds)
            return defaults.object(forKey: "skipBackwardSeconds") as? Int ?? 15
        }
        set {
            withMutation(keyPath: \.skipBackwardSeconds) {
                defaults.set(newValue, forKey: "skipBackwardSeconds")
            }
        }
    }
    
    // MARK: - Headphone / Remote Command Actions
    
    var nextTrackAction: RemoteCommandAction {
        get {
            access(keyPath: \.nextTrackAction)
            guard let raw = defaults.string(forKey: "nextTrackAction"),
                  let action = RemoteCommandAction(rawValue: raw) else { return .defaultNextTrack }
            return action
        }
        set {
            withMutation(keyPath: \.nextTrackAction) {
                defaults.set(newValue.rawValue, forKey: "nextTrackAction")
            }
        }
    }
    
    var previousTrackAction: RemoteCommandAction {
        get {
            access(keyPath: \.previousTrackAction)
            guard let raw = defaults.string(forKey: "previousTrackAction"),
                  let action = RemoteCommandAction(rawValue: raw) else { return .skipBack }
            return action
        }
        set {
            withMutation(keyPath: \.previousTrackAction) {
                defaults.set(newValue.rawValue, forKey: "previousTrackAction")
            }
        }
    }
    
    // MARK: - Sync Settings
    
    var syncInterval: Int {
        get {
            access(keyPath: \.syncInterval)
            return defaults.object(forKey: "syncInterval") as? Int ?? 60
        }
        set {
            withMutation(keyPath: \.syncInterval) {
                defaults.set(newValue, forKey: "syncInterval")
            }
        }
    }
    
    /// What `syncConflictStrategy` reads when the key is missing or unknown, and what every call site that has no
    /// `SettingsManager` to ask uses. `.ask` never silently overwrites a position this device has played. A call
    /// site writes `?? SettingsManager.defaultSyncConflictStrategy`, never its own literal
    /// (`SyncStrategyCallSiteGuardTests.test_noCallSiteSpellsItsOwnStrategyFallback`).
    static let defaultSyncConflictStrategy: SyncStrategy = .ask

    var syncConflictStrategy: SyncStrategy {
        get {
            access(keyPath: \.syncConflictStrategy)
            guard let raw = defaults.string(forKey: "syncConflictStrategy"),
                  let strategy = SyncStrategy(rawValue: raw) else { return Self.defaultSyncConflictStrategy }
            return strategy
        }
        set {
            withMutation(keyPath: \.syncConflictStrategy) {
                defaults.set(newValue.rawValue, forKey: "syncConflictStrategy")
                defaults.removeObject(forKey: Self.heldServerValueKey(forWireKey: "syncConflictStrategy"))
            }
        }
    }
    
    // MARK: - Annotations (Notes)

    /// Obsidian vault name for deep-linking notes via `obsidian://` URI.
    /// Empty string means the user hasn't configured a vault.
    var obsidianVaultName: String {
        get {
            access(keyPath: \.obsidianVaultName)
            return defaults.string(forKey: "obsidianVaultName") ?? ""
        }
        set {
            withMutation(keyPath: \.obsidianVaultName) {
                defaults.set(newValue, forKey: "obsidianVaultName")
            }
        }
    }

    // MARK: - Episode export (local only, never synced, no contract change)

    /// The export sheet's section ids that are switched OFF, remembered on this device. Seeded with the sections
    /// that start unticked, so a section added later starts on.
    var episodeExportUncheckedSections: [String] {
        get {
            access(keyPath: \.episodeExportUncheckedSections)
            return defaults.stringArray(forKey: "episodeExport.uncheckedSections.v1")
                ?? [EpisodeNoteSection.transcript.rawValue, EpisodeNoteSection.translations.rawValue]
        }
        set {
            withMutation(keyPath: \.episodeExportUncheckedSections) {
                defaults.set(newValue, forKey: "episodeExport.uncheckedSections.v1")
            }
        }
    }

    /// The security-scoped bookmark of the folder "Save to Folder" writes into. nil means no folder is set.
    var episodeExportFolderBookmark: Data? {
        get {
            access(keyPath: \.episodeExportFolderBookmark)
            return defaults.data(forKey: "episodeExport.folderBookmark.v1")
        }
        set {
            withMutation(keyPath: \.episodeExportFolderBookmark) {
                defaults.set(newValue, forKey: "episodeExport.folderBookmark.v1")
            }
        }
    }

    /// The chosen folder's display name, for Settings and the sheet. nil means no folder is set.
    var episodeExportFolderName: String? {
        get {
            access(keyPath: \.episodeExportFolderName)
            return defaults.string(forKey: "episodeExport.folderName.v1")
        }
        set {
            withMutation(keyPath: \.episodeExportFolderName) {
                defaults.set(newValue, forKey: "episodeExport.folderName.v1")
            }
        }
    }

    /// The prefix of every profile's notes cursor key (`annotationsSyncedAt_<profileId>`).
    static let annotationsCursorKeyPrefix = "annotationsSyncedAt_"

    /// The retired global notes cursor. Not adopted by any profile: it has no reliable owner (it was written by whichever account
    /// last synced, and an account switch never reset it), so the active profile does one full pull after the update instead.
    /// Removed wherever cursors are cleared, so it does not linger.
    static let legacyAnnotationCursorKey = "lastAnnotationSyncedAt"

    /// Storage key for one profile's notes delta cursor (`GET /annotations?since=`).
    static func annotationsCursorKey(profileId: String) -> String { "\(annotationsCursorKeyPrefix)\(profileId)" }

    /// The cursor for `GET /annotations?since=` on this profile, or nil before its first pull (a full pull). The server's string,
    /// verbatim. Never global: a cursor carried to another profile would pull a delta from the other account's position, and the
    /// notes older than it would never arrive.
    func annotationsSyncedAt(profileId: String) -> String? {
        defaults.string(forKey: Self.annotationsCursorKey(profileId: profileId))
    }

    /// Stores a notes page's `syncedAt` under the profile the sync started for, as received.
    func setAnnotationsSyncedAt(_ cursor: String, profileId: String) {
        defaults.set(cursor, forKey: Self.annotationsCursorKey(profileId: profileId))
    }

    /// Removes every profile's notes cursor and the retired global one: the next pull of each profile is a full one. Removed,
    /// never zeroed.
    func clearAnnotationCursors() {
        Self.removeAnnotationCursors(from: defaults)
    }

    /// `clearAnnotationCursors()` for a defaults store that has no `SettingsManager` at hand (store recovery).
    static func removeAnnotationCursors(from defaults: UserDefaults) {
        for key in defaults.dictionaryRepresentation().keys where key.hasPrefix(annotationsCursorKeyPrefix) {
            defaults.removeObject(forKey: key)
        }
        defaults.removeObject(forKey: legacyAnnotationCursorKey)
    }

    /// Storage key for one profile's translations delta cursor.
    static func translationsCursorKey(profileId: String) -> String { "translationsSyncedAt_\(profileId)" }

    /// The cursor for `GET /translations?since=` on this profile, or nil before its first pull (a full pull). The server's string,
    /// verbatim: fractional seconds, never reformatted. Never global: a cursor carried to another profile would skip its records.
    func translationsSyncedAt(profileId: String) -> String? {
        defaults.string(forKey: Self.translationsCursorKey(profileId: profileId))
    }

    /// Stores the delta's `syncedAt` as received. Only the delta's: the push reply's `syncedAt` is not a cursor.
    func setTranslationsSyncedAt(_ cursor: String, profileId: String) {
        defaults.set(cursor, forKey: Self.translationsCursorKey(profileId: profileId))
    }

    /// One-time guard for the annotation snake_case→camelCase push heal.
    /// When false on launch, the app re-dirties all local annotations and clears
    /// every profile's notes cursor (`clearAnnotationCursors()`) so the next sync re-pushes notes stranded by the
    /// broken push and re-pulls full server state. Set true after it runs once.
    var didHealAnnotationSyncCasing: Bool {
        get {
            access(keyPath: \.didHealAnnotationSyncCasing)
            return defaults.bool(forKey: "didHealAnnotationSyncCasing")
        }
        set {
            withMutation(keyPath: \.didHealAnnotationSyncCasing) {
                defaults.set(newValue, forKey: "didHealAnnotationSyncCasing")
            }
        }
    }

    /// One-time guard for the annotation ID-casing migration —
    /// unrelated to `didHealAnnotationSyncCasing` above,
    /// which fixes a JSON key-casing bug, not this UUID-string-casing one.
    /// When false on launch, every stored annotation id is lowercased (and
    /// any post-lowercase collision merged) before the first sync runs — see
    /// `AnnotationService.migrateAnnotationIdCasing()`. Set true after it
    /// runs once.
    var didMigrateAnnotationIdCasing: Bool {
        get {
            access(keyPath: \.didMigrateAnnotationIdCasing)
            return defaults.bool(forKey: "didMigrateAnnotationIdCasing")
        }
        set {
            withMutation(keyPath: \.didMigrateAnnotationIdCasing) {
                defaults.set(newValue, forKey: "didMigrateAnnotationIdCasing")
            }
        }
    }

    /// Remote folder path on Nextcloud for note sync (relative to user's WebDAV root).
    /// Default: `Notes/YourPods`.
    var nextcloudNotesFolder: String {
        get {
            access(keyPath: \.nextcloudNotesFolder)
            return defaults.string(forKey: "nextcloudNotesFolder") ?? NextcloudNotesService.defaultFolder
        }
        set {
            withMutation(keyPath: \.nextcloudNotesFolder) {
                defaults.set(newValue, forKey: "nextcloudNotesFolder")
            }
        }
    }

    /// How to export notes to Obsidian. Default: per-episode file.
    var obsidianExportMode: ObsidianExportMode {
        get {
            access(keyPath: \.obsidianExportMode)
            guard let raw = defaults.string(forKey: "obsidianExportMode"),
                  let mode = ObsidianExportMode(rawValue: raw) else { return .perEpisode }
            return mode
        }
        set {
            withMutation(keyPath: \.obsidianExportMode) {
                defaults.set(newValue.rawValue, forKey: "obsidianExportMode")
            }
        }
    }

    /// Which backend to use for Nextcloud notes sync: raw WebDAV or Notes REST API.
    /// Default: `.webdav` (universal — works without Nextcloud Notes app).
    var nextcloudNotesMode: NextcloudNotesMode {
        get {
            access(keyPath: \.nextcloudNotesMode)
            guard let raw = defaults.string(forKey: "nextcloudNotesMode"),
                  let mode = NextcloudNotesMode(rawValue: raw) else { return .webdav }
            return mode
        }
        set {
            withMutation(keyPath: \.nextcloudNotesMode) {
                defaults.set(newValue.rawValue, forKey: "nextcloudNotesMode")
            }
        }
    }

    /// Whether to automatically sync notes to Nextcloud on each sync cycle.
    /// Only applies to gPodder/Nextcloud profiles. Default: false.
    var nextcloudNotesSyncEnabled: Bool {
        get {
            access(keyPath: \.nextcloudNotesSyncEnabled)
            return defaults.bool(forKey: "nextcloudNotesSyncEnabled")
        }
        set {
            withMutation(keyPath: \.nextcloudNotesSyncEnabled) {
                defaults.set(newValue, forKey: "nextcloudNotesSyncEnabled")
            }
        }
    }
    
    // MARK: - Display Settings
    
    var appearance: AppAppearance {
        get {
            access(keyPath: \.appearance)
            guard let raw = defaults.string(forKey: "appearance"),
                  let mode = AppAppearance(rawValue: raw) else { return .system }
            return mode
        }
        set {
            withMutation(keyPath: \.appearance) {
                defaults.set(newValue.rawValue, forKey: "appearance")
            }
        }
    }
    
    var glassAppearance: GlassAppearance {
        get {
            access(keyPath: \.glassAppearance)
            guard let raw = defaults.string(forKey: "glassAppearance"),
                  let mode = GlassAppearance(rawValue: raw) else { return .regular }
            return mode
        }
        set {
            withMutation(keyPath: \.glassAppearance) {
                defaults.set(newValue.rawValue, forKey: "glassAppearance")
                defaults.removeObject(forKey: Self.heldServerValueKey(forWireKey: "glassAppearance"))
            }
        }
    }
    
    var showPercentListened: Bool {
        get {
            access(keyPath: \.showPercentListened)
            return defaults.object(forKey: "showPercentListened") as? Bool ?? true
        }
        set {
            withMutation(keyPath: \.showPercentListened) {
                defaults.set(newValue, forKey: "showPercentListened")
            }
        }
    }
    
    var tabBarDisplayMode: TabBarDisplayMode {
        get {
            access(keyPath: \.tabBarDisplayMode)
            guard let raw = defaults.string(forKey: "tabBarDisplayMode"),
                  let mode = TabBarDisplayMode(rawValue: raw) else { return .textAndIcon }
            return mode
        }
        set {
            withMutation(keyPath: \.tabBarDisplayMode) {
                defaults.set(newValue.rawValue, forKey: "tabBarDisplayMode")
            }
        }
    }
    
    // MARK: - Auto-Queue / Download Defaults
    
    var defaultAutoQueueMode: AutoQueueMode {
        get {
            access(keyPath: \.defaultAutoQueueMode)
            guard let raw = defaults.string(forKey: "defaultAutoQueueMode"),
                  let mode = AutoQueueMode(rawValue: raw) else { return .off }
            return mode
        }
        set {
            withMutation(keyPath: \.defaultAutoQueueMode) {
                defaults.set(newValue.rawValue, forKey: "defaultAutoQueueMode")
                defaults.removeObject(forKey: Self.heldServerValueKey(forWireKey: "autopilot"))
            }
        }
    }
    
    var defaultArchiveOnComplete: Bool {
        get {
            access(keyPath: \.defaultArchiveOnComplete)
            return defaults.bool(forKey: "defaultArchiveOnComplete")
        }
        set {
            withMutation(keyPath: \.defaultArchiveOnComplete) {
                defaults.set(newValue, forKey: "defaultArchiveOnComplete")
            }
        }
    }
    
    var defaultAutoDownload: Bool {
        get {
            access(keyPath: \.defaultAutoDownload)
            return defaults.bool(forKey: "defaultAutoDownload")
        }
        set {
            withMutation(keyPath: \.defaultAutoDownload) {
                defaults.set(newValue, forKey: "defaultAutoDownload")
            }
        }
    }
    
    var autoDownloadNetworkPolicy: AutoDownloadNetworkPolicy {
        get {
            access(keyPath: \.autoDownloadNetworkPolicy)
            guard let raw = defaults.string(forKey: "autoDownloadNetworkPolicy"),
                  let policy = AutoDownloadNetworkPolicy(rawValue: raw) else { return .wifiOnly }
            return policy
        }
        set {
            withMutation(keyPath: \.autoDownloadNetworkPolicy) {
                defaults.set(newValue.rawValue, forKey: "autoDownloadNetworkPolicy")
            }
        }
    }
    
    var defaultDownloadCleanupPolicy: DownloadCleanupPolicy {
        get {
            access(keyPath: \.defaultDownloadCleanupPolicy)
            // Try new key first
            if let raw = defaults.string(forKey: "defaultDownloadCleanupPolicy"),
               let policy = DownloadCleanupPolicy(rawValue: raw) {
                return policy
            }
            // Migrate from legacy Bool key
            if defaults.object(forKey: "defaultRemoveAfterPlay") != nil {
                return defaults.bool(forKey: "defaultRemoveAfterPlay") ? .oncePlayed : .never
            }
            return .oncePlayed
        }
        set {
            withMutation(keyPath: \.defaultDownloadCleanupPolicy) {
                defaults.set(newValue.rawValue, forKey: "defaultDownloadCleanupPolicy")
            }
        }
    }
    
    // MARK: - Queue Management
    
    var queueRemovalAction: QueueRemovalAction {
        get {
            access(keyPath: \.queueRemovalAction)
            guard let raw = defaults.string(forKey: "queueRemovalAction"),
                  let action = QueueRemovalAction(rawValue: raw) else { return .ask }
            return action
        }
        set {
            withMutation(keyPath: \.queueRemovalAction) {
                defaults.set(newValue.rawValue, forKey: "queueRemovalAction")
                defaults.removeObject(forKey: Self.heldServerValueKey(forWireKey: "queueRemoval"))
            }
        }
    }
    
    var hasChosenQueueRemovalAction: Bool {
        get {
            access(keyPath: \.hasChosenQueueRemovalAction)
            return defaults.bool(forKey: "hasChosenQueueRemovalAction")
        }
        set {
            withMutation(keyPath: \.hasChosenQueueRemovalAction) {
                defaults.set(newValue, forKey: "hasChosenQueueRemovalAction")
            }
        }
    }

    // MARK: - Pro Nudge

    /// Whether the user tapped "Don't show this again" on the Settings Pro
    /// upgrade nudge. Persisted so the row stays hidden across launches. Pro
    /// users never see the row regardless of this flag (the account-header tier
    /// badge covers them). Defaults to `false` so a fresh install shows it once.
    var proNudgeDismissed: Bool {
        get {
            access(keyPath: \.proNudgeDismissed)
            return defaults.bool(forKey: "proNudgeDismissed")
        }
        set {
            withMutation(keyPath: \.proNudgeDismissed) {
                defaults.set(newValue, forKey: "proNudgeDismissed")
            }
        }
    }

    // MARK: - Ultra offer row

    /// Whether the listener chose "Don't show again" on the Ultra offer sheet. It hides the Settings Ultra row,
    /// never the plan line, and it is the row's own key: the Pro row's `proNudgeDismissed` is a different choice. Local to this device,
    /// like `proNudgeDismissed`: it is not a synced setting. Defaults to `false`, so the row shows until the listener hides it.
    var ultraOfferDismissed: Bool {
        get {
            access(keyPath: \.ultraOfferDismissed)
            return defaults.bool(forKey: "ultraOfferDismissed")
        }
        set {
            withMutation(keyPath: \.ultraOfferDismissed) {
                defaults.set(newValue, forKey: "ultraOfferDismissed")
            }
        }
    }

    // MARK: - Feed Cache
    
    /// How many hours a saved copy of a publisher's chapters or transcript is used before it is fetched again (`FeedCacheLifetime`).
    /// Device-local: not in `asProfilePayload`. A value stored before the default became 24 (it was 4) stays as it is.
    var feedCacheDurationHours: Int {
        get {
            access(keyPath: \.feedCacheDurationHours)
            return defaults.object(forKey: "feedCacheDurationHours") as? Int ?? FeedCacheLifetime.defaultHours
        }
        set {
            withMutation(keyPath: \.feedCacheDurationHours) {
                defaults.set(newValue, forKey: "feedCacheDurationHours")
            }
        }
    }
    
    // MARK: - Search Provider
    
    var searchProvider: SearchProvider {
        get {
            access(keyPath: \.searchProvider)
            guard let raw = defaults.string(forKey: "searchProvider"),
                  let provider = SearchProvider(rawValue: raw) else { return .itunes }
            return provider
        }
        set {
            withMutation(keyPath: \.searchProvider) {
                defaults.set(newValue.rawValue, forKey: "searchProvider")
            }
        }
    }
    
    var podcastIndexApiKey: String? {
        get {
            access(keyPath: \.podcastIndexApiKey)
            return KeychainHelper.shared.podcastIndexCredential(forAccount: "apiKey")
        }
        set {
            withMutation(keyPath: \.podcastIndexApiKey) {
                if let value = newValue, !value.isEmpty {
                    KeychainHelper.shared.savePodcastIndexCredential(value, forAccount: "apiKey")
                } else {
                    KeychainHelper.shared.deletePodcastIndexCredential(forAccount: "apiKey")
                }
            }
        }
    }
    
    var podcastIndexApiSecret: String? {
        get {
            access(keyPath: \.podcastIndexApiSecret)
            return KeychainHelper.shared.podcastIndexCredential(forAccount: "apiSecret")
        }
        set {
            withMutation(keyPath: \.podcastIndexApiSecret) {
                if let value = newValue, !value.isEmpty {
                    KeychainHelper.shared.savePodcastIndexCredential(value, forAccount: "apiSecret")
                } else {
                    KeychainHelper.shared.deletePodcastIndexCredential(forAccount: "apiSecret")
                }
            }
        }
    }
    
    // MARK: - Apple Watch
    
    var watchSyncEnabled: Bool {
        get {
            access(keyPath: \.watchSyncEnabled)
            return defaults.object(forKey: "watchSyncEnabled") as? Bool ?? true
        }
        set {
            withMutation(keyPath: \.watchSyncEnabled) {
                defaults.set(newValue, forKey: "watchSyncEnabled")
            }
        }
    }
    
    var watchSyncPodcastLimit: Int {
        get {
            access(keyPath: \.watchSyncPodcastLimit)
            return defaults.object(forKey: "watchSyncPodcastLimit") as? Int ?? 5
        }
        set {
            withMutation(keyPath: \.watchSyncPodcastLimit) {
                defaults.set(newValue, forKey: "watchSyncPodcastLimit")
            }
        }
    }
    
    /// The version of the last feed-login set the iPhone gave the watch. The watch
    /// applies only a strictly newer set, so the next one is never below this, even after a relaunch with the clock set
    /// back. A number, never a login. Device-local: `asProfilePayload` lists every synced key and this isn't one. Not
    /// observed, because nothing on screen reads it.
    var watchFeedCredentialVersion: Int64 {
        get { (defaults.object(forKey: "watchFeedCredentialVersion") as? NSNumber)?.int64Value ?? 0 }
        set { defaults.set(NSNumber(value: newValue), forKey: "watchFeedCredentialVersion") }
    }

    /// Interval (in seconds) at which the watch sends position updates to the phone
    /// during on-watch playback. Lower values = more timely sync but higher battery drain.
    /// Clamped to a minimum of 10 seconds.
    var watchPositionSyncInterval: Int {
        get {
            access(keyPath: \.watchPositionSyncInterval)
            return defaults.object(forKey: "watchPositionSyncInterval") as? Int ?? 30
        }
        set {
            withMutation(keyPath: \.watchPositionSyncInterval) {
                defaults.set(max(newValue, 10), forKey: "watchPositionSyncInterval")
            }
        }
    }
    
    /// Whether watch downloads should be restricted to Wi-Fi only.
    /// Separate from the iPhone's autoDownloadNetworkPolicy because the
    /// watch has much tighter battery and radio constraints.
    /// Default: true (Wi-Fi only) to preserve watch battery.
    var watchDownloadWiFiOnly: Bool {
        get {
            access(keyPath: \.watchDownloadWiFiOnly)
            return defaults.object(forKey: "watchDownloadWiFiOnly") as? Bool ?? true
        }
        set {
            withMutation(keyPath: \.watchDownloadWiFiOnly) {
                defaults.set(newValue, forKey: "watchDownloadWiFiOnly")
            }
        }
    }
    
    // MARK: - Background Refresh
    
    var backgroundRefreshEnabled: Bool {
        get {
            access(keyPath: \.backgroundRefreshEnabled)
            return defaults.object(forKey: "backgroundRefreshEnabled") as? Bool ?? true
        }
        set {
            withMutation(keyPath: \.backgroundRefreshEnabled) {
                defaults.set(newValue, forKey: "backgroundRefreshEnabled")
            }
        }
    }
    
    var backgroundRefreshInterval: Int {
        get {
            access(keyPath: \.backgroundRefreshInterval)
            return defaults.object(forKey: "backgroundRefreshInterval") as? Int ?? 60
        }
        set {
            withMutation(keyPath: \.backgroundRefreshInterval) {
                defaults.set(newValue, forKey: "backgroundRefreshInterval")
            }
        }
    }
    
    /// Whether to post local notifications when new episodes are discovered during background refresh.
    /// Default: false (privacy-first — users must opt in).
    var newEpisodeNotificationsEnabled: Bool {
        get {
            access(keyPath: \.newEpisodeNotificationsEnabled)
            return defaults.bool(forKey: "newEpisodeNotificationsEnabled")
        }
        set {
            withMutation(keyPath: \.newEpisodeNotificationsEnabled) {
                defaults.set(newValue, forKey: "newEpisodeNotificationsEnabled")
            }
        }
    }
    
    /// Whether to show unplayed episode count as the app icon badge.
    /// Independent from notifications — users can enable badges, notifications, or both.
    /// Default: false (privacy-first — users must opt in).
    var appBadgeEnabled: Bool {
        get {
            access(keyPath: \.appBadgeEnabled)
            return defaults.bool(forKey: "appBadgeEnabled")
        }
        set {
            withMutation(keyPath: \.appBadgeEnabled) {
                defaults.set(newValue, forKey: "appBadgeEnabled")
            }
        }
    }
    
    // MARK: - gPodder Settings
    
    var hidePlayedEpisodes: Bool {
        get {
            access(keyPath: \.hidePlayedEpisodes)
            return defaults.bool(forKey: "hidePlayedEpisodes")
        }
        set {
            withMutation(keyPath: \.hidePlayedEpisodes) {
                defaults.set(newValue, forKey: "hidePlayedEpisodes")
            }
        }
    }
    
    // MARK: - Auto-Hide Old Episodes
    
    /// When true, automatically hide all but the most recent episodes when subscribing to a new podcast.
    var autoHideOldEpisodes: Bool {
        get {
            access(keyPath: \.autoHideOldEpisodes)
            return defaults.object(forKey: "autoHideOldEpisodes") as? Bool ?? true
        }
        set {
            withMutation(keyPath: \.autoHideOldEpisodes) {
                defaults.set(newValue, forKey: "autoHideOldEpisodes")
            }
        }
    }
    
    /// Number of most recent episodes to keep visible when auto-hiding. Default: 3.
    var autoHideKeepRecentCount: Int {
        get {
            access(keyPath: \.autoHideKeepRecentCount)
            return defaults.object(forKey: "autoHideKeepRecentCount") as? Int ?? 3
        }
        set {
            withMutation(keyPath: \.autoHideKeepRecentCount) {
                defaults.set(newValue, forKey: "autoHideKeepRecentCount")
            }
        }
    }
    
    // MARK: - Duration-Based Auto-Hide
    
    /// When true, automatically hide episodes that have been unplayed for longer
    /// than `autoHideUnplayedDays`. Runs on each sync/refresh cycle.
    var autoHideUnplayedEnabled: Bool {
        get {
            access(keyPath: \.autoHideUnplayedEnabled)
            return defaults.bool(forKey: "autoHideUnplayedEnabled")
        }
        set {
            withMutation(keyPath: \.autoHideUnplayedEnabled) {
                defaults.set(newValue, forKey: "autoHideUnplayedEnabled")
            }
        }
    }
    
    /// Number of days an episode can remain unplayed before being auto-hidden. Default: 30.
    var autoHideUnplayedDays: Int {
        get {
            access(keyPath: \.autoHideUnplayedDays)
            return defaults.object(forKey: "autoHideUnplayedDays") as? Int ?? 30
        }
        set {
            withMutation(keyPath: \.autoHideUnplayedDays) {
                defaults.set(newValue, forKey: "autoHideUnplayedDays")
            }
        }
    }
    
    // MARK: - Recently Updated Limit
    
    /// Maximum number of episodes to show in the Recently Updated section. Default: 27.
    var recentlyUpdatedLimit: Int {
        get {
            access(keyPath: \.recentlyUpdatedLimit)
            return defaults.object(forKey: "recentlyUpdatedLimit") as? Int ?? RecentlyUpdatedFilter.Preferences.defaultTotal
        }
        set {
            withMutation(keyPath: \.recentlyUpdatedLimit) {
                defaults.set(newValue, forKey: "recentlyUpdatedLimit")
            }
        }
    }

    /// Local default for how many episodes from each show can appear in Recently Updated.
    var recentlyUpdatedPerPodcastLimit: Int {
        get {
            access(keyPath: \.recentlyUpdatedPerPodcastLimit)
            let stored = defaults.object(forKey: "recentlyUpdatedPerPodcastLimit") as? Int
                ?? RecentlyUpdatedFilter.Preferences.defaultPerPodcast
            return RecentlyUpdatedFilter.Preferences.clampPerPodcast(stored)
        }
        set {
            let limit = RecentlyUpdatedFilter.Preferences.clampPerPodcast(newValue)
            guard limit != recentlyUpdatedPerPodcastLimit else { return }
            withMutation(keyPath: \.recentlyUpdatedPerPodcastLimit) {
                defaults.set(limit, forKey: "recentlyUpdatedPerPodcastLimit")
            }
        }
    }

    private var recentlyUpdatedFeedOverrides: [String: Int] {
        access(keyPath: \.recentlyUpdatedFeedOverrides)
        return defaults.dictionary(forKey: "recentlyUpdatedFeedOverrides")?.compactMapValues { value in
            guard let count = value as? Int, RecentlyUpdatedFilter.Preferences.perPodcastChoices.contains(count) else {
                return nil
            }
            return count
        } ?? [:]
    }

    func recentlyUpdatedLimitOverride(for feedURL: String) -> Int? {
        recentlyUpdatedFeedOverrides[feedURL]
    }

    /// Feed preferences follow the local feed across profiles. Clearing an override resumes inheritance.
    @MainActor
    func setRecentlyUpdatedLimitOverride(_ limit: Int?, for feedURL: String) {
        var overrides = recentlyUpdatedFeedOverrides
        let validLimit = limit.flatMap { RecentlyUpdatedFilter.Preferences.perPodcastChoices.contains($0) ? $0 : nil }
        guard overrides[feedURL] != validLimit else { return }
        overrides[feedURL] = validLimit
        withMutation(keyPath: \.recentlyUpdatedFeedOverrides) {
            defaults.set(overrides, forKey: "recentlyUpdatedFeedOverrides")
        }
    }

    /// A renamed feed keeps the user's old override unless the destination already has one.
    @MainActor
    func migrateRecentlyUpdatedLimitOverride(from oldUrl: String, to newUrl: String) {
        guard oldUrl != newUrl else { return }
        var overrides = recentlyUpdatedFeedOverrides
        guard let oldLimit = overrides.removeValue(forKey: oldUrl) else { return }
        if overrides[newUrl] == nil { overrides[newUrl] = oldLimit }
        withMutation(keyPath: \.recentlyUpdatedFeedOverrides) {
            defaults.set(overrides, forKey: "recentlyUpdatedFeedOverrides")
        }
    }

    var recentEpisodePreferences: RecentlyUpdatedFilter.Preferences {
        .init(total: recentlyUpdatedLimit, perPodcast: recentlyUpdatedPerPodcastLimit,
              feedOverrides: recentlyUpdatedFeedOverrides)
    }

    /// Rows in the Recently Updated grid. Default: 2 — today's fixed value.
    ///
    /// Clamped on write, by the setter, which is also the path `applyServerValues`
    /// takes for a remote value (web mirrors this setting, so a newer client's
    /// choice can arrive out of range). Clamped again on read, for a value
    /// stored in defaults some other way.
    var recentRows: Int {
        get {
            access(keyPath: \.recentRows)
            let stored = defaults.object(forKey: "recentRows") as? Int ?? 2
            return RecentGridLayout.clampRows(stored)
        }
        set {
            withMutation(keyPath: \.recentRows) {
                defaults.set(RecentGridLayout.clampRows(newValue), forKey: "recentRows")
            }
        }
    }

    /// Artwork size for the Recently Updated cards. Default: `.default`.
    ///
    /// An unrecognized stored string reads back as `.default` but is NOT
    /// rewritten: a size a newer client understands must survive a round trip
    /// through this build rather than being downgraded for every device.
    var recentArtworkSize: RecentArtworkSize {
        get {
            access(keyPath: \.recentArtworkSize)
            let raw = defaults.string(forKey: "recentArtworkSize") ?? RecentArtworkSize.default.rawValue
            return RecentArtworkSize(rawValue: raw) ?? .default
        }
        set {
            withMutation(keyPath: \.recentArtworkSize) {
                defaults.set(newValue.rawValue, forKey: "recentArtworkSize")
                defaults.removeObject(forKey: Self.heldServerValueKey(forWireKey: "recentArtworkSize"))
            }
        }
    }

    // MARK: - Top Shows

    /// Chart visibility is a device-local preference, outside the synced profile and Home layout.
    var showTopShowsInSearch: Bool {
        get {
            access(keyPath: \.showTopShowsInSearch)
            return defaults.object(forKey: "showTopShowsInSearch") as? Bool ?? true
        }
        set {
            withMutation(keyPath: \.showTopShowsInSearch) {
                defaults.set(newValue, forKey: "showTopShowsInSearch")
            }
        }
    }

    var showTopShowsOnHome: Bool {
        get {
            access(keyPath: \.showTopShowsOnHome)
            return defaults.bool(forKey: "showTopShowsOnHome")
        }
        set {
            withMutation(keyPath: \.showTopShowsOnHome) {
                defaults.set(newValue, forKey: "showTopShowsOnHome")
            }
        }
    }

    // MARK: - What's New and News (device-local)

    /// The marketing version whose What's New highlights were last seen: written by "Got it", and by completing onboarding on a fresh
    /// install (`hasCompletedOnboarding`). Nil until then; setting nil removes the key. Read by `WhatsNewVisibility.showsHighlights`.
    /// Device-local, never in `asProfilePayload()`.
    var whatsNewLastSeenVersion: String? {
        get {
            access(keyPath: \.whatsNewLastSeenVersion)
            return defaults.string(forKey: "whatsNewLastSeenVersion")
        }
        set {
            withMutation(keyPath: \.whatsNewLastSeenVersion) {
                if let newValue {
                    defaults.set(newValue, forKey: "whatsNewLastSeenVersion")
                } else {
                    defaults.removeObject(forKey: "whatsNewLastSeenVersion")
                }
            }
        }
    }

    /// Settings › Home's switch for the What's New highlights on Home. On by default; off hides them for good
    /// (`WhatsNewVisibility.showsHighlights`). Device-local, never in `asProfilePayload()`.
    var showWhatsNewOnHome: Bool {
        get {
            access(keyPath: \.showWhatsNewOnHome)
            return defaults.object(forKey: "showWhatsNewOnHome") as? Bool ?? true
        }
        set {
            withMutation(keyPath: \.showWhatsNewOnHome) {
                defaults.set(newValue, forKey: "showWhatsNewOnHome")
            }
        }
    }

    /// The ids of the news items the listener dismissed from Home. Empty until one is. Device-local, never in `asProfilePayload()`.
    var newsDismissedIDs: Set<String> {
        get {
            access(keyPath: \.newsDismissedIDs)
            return Set(defaults.stringArray(forKey: "newsDismissedIDs") ?? [])
        }
        set {
            withMutation(keyPath: \.newsDismissedIDs) {
                defaults.set(Array(newValue).sorted(), forKey: "newsDismissedIDs")
            }
        }
    }

    /// This binary's marketing version (`CFBundleShortVersionString`), or an empty string, which `WhatsNewVisibility` reads as
    /// unparseable (no highlights), when the bundle has none.
    static let bundleMarketingVersion = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? ""

    /// News from YourPods: the switch a listener with no YourPods account turns on to have the app download What's New and News
    /// from yourpods.app. Off by default, so nothing is fetched until they say yes; on, it hides
    /// the Get Started isolation note (`GetStartedIsolationNote.shows`). Device-local, never in `asProfilePayload()`.
    var newsFromYourPodsOptIn: Bool {
        get {
            access(keyPath: \.newsFromYourPodsOptIn)
            return defaults.bool(forKey: "newsFromYourPodsOptIn")
        }
        set {
            withMutation(keyPath: \.newsFromYourPodsOptIn) {
                defaults.set(newValue, forKey: "newsFromYourPodsOptIn")
            }
        }
    }

    // MARK: - Customizable Layout

    /// Ordered Home sections, including entries this build cannot render.
    ///
    /// Reconciled on read *and* on write, so no path can persist an array that
    /// violates the rules — not a corrupt store, not a hand-edited plist, not a
    /// future sync. Stored globally rather than per-profile, consistent with
    /// every other key here: a layout carrying group sections will legitimately
    /// fail to resolve them after a profile switch, and those sections simply do
    /// not render under the other profile and return intact on switching back.
    var homeSectionsLayout: [LayoutItem] {
        get {
            access(keyPath: \.homeSectionsLayout)
            return Self.readLayout(from: defaults, key: "homeSectionsLayout", catalog: LayoutCatalog.homeSections, pinned: [])
        }
        set {
            withMutation(keyPath: \.homeSectionsLayout) {
                Self.writeLayout(newValue, to: defaults, key: "homeSectionsLayout", catalog: LayoutCatalog.homeSections, pinned: [])
            }
        }
    }

    /// Ordered tab bar destinations. `settings` is pinned visible on both read
    /// and write — it is the only route back to the editor that hid it.
    var navItemsLayout: [LayoutItem] {
        get {
            access(keyPath: \.navItemsLayout)
            return Self.readLayout(from: defaults, key: "navItemsLayout",
                                   catalog: LayoutCatalog.navItems,
                                   pinned: [TabDestination.pinned.rawValue])
        }
        set {
            withMutation(keyPath: \.navItemsLayout) {
                Self.writeLayout(newValue, to: defaults, key: "navItemsLayout",
                                 catalog: LayoutCatalog.navItems,
                                 pinned: [TabDestination.pinned.rawValue])
            }
        }
    }

    /// Ordered Quick Action buttons, including entries this build cannot render.
    ///
    /// Reconciled on read *and* on write, like the other arrays. Synced as
    /// `quickActionButtons` from 26.9 — web carries it by passthrough
    /// and draws nothing for it.
    ///
    /// ⚠️ **Every write through this setter is a deliberate user edit**, and marks the
    /// row as one (`quickActionButtonsDeliberatelyEdited`). That marker is what lets the
    /// key onto the wire at all — see there. Sync adopts a remote row through
    /// `adoptQuickActionsLayout`, which does not mark it. A programmatic write that is
    /// not the user's (a migration, a reset nobody asked for) must not come through here.
    var quickActionsLayout: [LayoutItem] {
        get {
            access(keyPath: \.quickActionsLayout)
            return Self.readLayout(from: defaults, key: "quickActionsLayout", catalog: LayoutCatalog.quickActions, pinned: [])
        }
        set {
            withMutation(keyPath: \.quickActionsLayout) {
                Self.writeLayout(newValue, to: defaults, key: "quickActionsLayout", catalog: LayoutCatalog.quickActions, pinned: [])
                defaults.set(true, forKey: Self.quickActionButtonsEditedKey)
            }
        }
    }

    /// Store a Quick Actions row that came from the server. Not an edit: it leaves
    /// `quickActionButtonsDeliberatelyEdited` exactly as it was.
    private func adoptQuickActionsLayout(_ layout: [LayoutItem]) {
        withMutation(keyPath: \.quickActionsLayout) {
            Self.writeLayout(layout, to: defaults, key: "quickActionsLayout", catalog: LayoutCatalog.quickActions, pinned: [])
        }
    }

    /// Whether the user has edited the Quick Actions row since it became a synced key —
    /// the gate on `quickActionButtons` ever being SENT.
    ///
    /// The key is a promotion of a setting that was device-local through 26.8, so devices
    /// hold different arrangements, legitimately, and the server holds none. Pushing on
    /// upgrade would make the first device to sync overwrite every other device's
    /// arrangement — with no undo and no notice — for a row nobody touched. So
    /// the key enters the payload on the user's first deliberate
    /// edit. This gates OUTBOUND only; inbound resolves exactly like the other layout
    /// keys, `syncConflictStrategy` included — under `.deviceWins` a pre-upgrade
    /// arrangement is kept against another device's row, and still not sent.
    ///
    /// Device-local and never cleared; not part of any profile payload. Do not copy
    /// `carPlayControls` for a future promotion — it had no prior state to destroy.
    var quickActionButtonsDeliberatelyEdited: Bool {
        defaults.bool(forKey: Self.quickActionButtonsEditedKey)
    }

    private static let quickActionButtonsEditedKey = "quickActionButtonsDeliberatelyEdited"

    /// Wire key for the Quick Actions row. NOT `quickActions*`: `quickActions` is already
    /// an entry `type` inside `homeSections` (whether the row shows on Home); this key is
    /// what is inside the row. Parent and child, named apart on purpose.
    static let quickActionButtonsWireKey = "quickActionButtons"

    /// Ordered CarPlay Now Playing controls, including entries this build
    /// cannot render.
    ///
    /// Reconciled on read *and* on write, like the other three arrays. The
    /// UserDefaults key is `carPlayControlsLayout`; the wire key is
    /// `carPlayControls` — the same deliberate split the other layouts use.
    var carPlayControlsLayout: [LayoutItem] {
        get {
            access(keyPath: \.carPlayControlsLayout)
            return Self.readLayout(from: defaults, key: "carPlayControlsLayout",
                                   catalog: LayoutCatalog.carPlayControls, pinned: [])
        }
        set {
            withMutation(keyPath: \.carPlayControlsLayout) {
                Self.writeLayout(newValue, to: defaults, key: "carPlayControlsLayout",
                                 catalog: LayoutCatalog.carPlayControls, pinned: [])
            }
        }
    }

    /// Layout keys on the wire. Two top-level siblings, deliberately NOT nested
    /// under a single `layout` object: the server merges with jsonb `||`, which
    /// is shallow and top-level-key only, so the merge unit is the top-level
    /// key. Nesting would force a client to resend keys it does not own — a
    /// read-modify-write, and exactly the clobber sparse PATCH exists to prevent.
    static let layoutWireKeys: Set<String> = ["homeSections", "navItems", "carPlayControls", quickActionButtonsWireKey]

    /// The platform seed for each layout wire key. Shared by
    /// `strippingUnsyncableLayoutKeys` (never transmit an untouched seed) and
    /// `effectiveBase` (never let an untouched seed read as a local edit) so the
    /// two can't drift and silently disagree about what "untouched" means for a
    /// key.
    static let layoutSeeds: [String: [LayoutItem]] = [
        "homeSections": LayoutCatalog.homeSections,
        "navItems": LayoutCatalog.navItems,
        "carPlayControls": LayoutCatalog.carPlayControls,
        quickActionButtonsWireKey: LayoutCatalog.quickActions
    ]

    /// Whether the last profile-settings pull was Pro-gated (402).
    ///
    /// The in-band signal for "this account is not Pro": it closes
    /// `proSyncWritesBlocked` and withholds the layout keys from the push set.
    /// Cleared by a Pro verdict (`recordProVerdict`). Left unchanged by network
    /// errors, so a Pro user offline keeps syncing their layout when they reconnect.
    /// Part of the account's tier memory: it reads `false` under any other account.
    var proSettingsReadGated: Bool {
        get {
            access(keyPath: \.proSettingsReadGated)
            return tierMemoryIsForActiveAccount && defaults.bool(forKey: Self.proSettingsReadGatedKey)
        }
        set {
            claimTierMemory(for: activeTierAccount)
            withMutation(keyPath: \.proSettingsReadGated) {
                defaults.set(newValue, forKey: Self.proSettingsReadGatedKey)
            }
        }
    }

    /// Whether the last queue PULL (`GET /queue`) was Pro-gated (402).
    ///
    /// Mirrors `proSettingsReadGated` exactly: the in-band signal for "this
    /// account is not Pro right now", set by `PlayerManager.syncQueueWithServer`
    /// and consulted by `pushQueueToProServer` before it will push at all. A
    /// gated read means this device cannot know the server's current queue, so
    /// a push here would go out `baseVersion: nil` — the destructive path.
    /// Part of the account's tier memory: it reads `false` under any other account.
    var proQueueReadGated: Bool {
        get {
            access(keyPath: \.proQueueReadGated)
            return tierMemoryIsForActiveAccount && defaults.bool(forKey: Self.proQueueReadGatedKey)
        }
        set {
            claimTierMemory(for: activeTierAccount)
            withMutation(keyPath: \.proQueueReadGated) {
                defaults.set(newValue, forKey: Self.proQueueReadGatedKey)
            }
        }
    }

    // MARK: - Ultra-only mode

    /// Storage key for `ultraOnlyProfileID`. Shipped builds keep it: renaming it drops every listener's mode.
    static let ultraOnlyProfileIDKey = "ultraOnlyProfileID"

    /// The id of the saved YourPods profile this device uses for Ultra only, or `nil` when the mode is absent
    /// (today's behaviour: Ultra works only while the YourPods profile is the active sync profile). `nil` removes
    /// the key.
    ///
    /// The raw stored value: read and written only through the `UltraAccountResolver` dependencies wired in `YourPodsApp`
    /// (and, later, the profile-removal path), so every set or clear goes through the resolver and re-applies the gate. Device-only,
    /// never a synced key, so it is deliberately absent from `asProfilePayload()` and carries no
    /// account tier memory.
    var ultraOnlyProfileID: String? {
        get {
            access(keyPath: \.ultraOnlyProfileID)
            return defaults.string(forKey: Self.ultraOnlyProfileIDKey)
        }
        set {
            withMutation(keyPath: \.ultraOnlyProfileID) {
                if let newValue { defaults.set(newValue, forKey: Self.ultraOnlyProfileIDKey) }
                else { defaults.removeObject(forKey: Self.ultraOnlyProfileIDKey) }
            }
        }
    }

    // MARK: - The last Ultra session answer

    /// Storage key for `lastUltraAdvisory`.
    static let lastUltraAdvisoryKey = "ultraLastSessionAdvisory"

    /// The last `/auth/session` Ultra answer and the account (its email, lowercased) it was for, as `UltraStore.advisory` last held
    /// it, kept so it outlives a relaunch. `nil` removes the key.
    ///
    /// Written only by `UltraStore` (both writers of its advisory, the 402 revoke included, and never from an advisory that names
    /// no account). Forgotten (`forgetLastUltraAdvisory(account:)`) when that account's profile is removed (`UltraDeviceState`) or
    /// when the account leaves the setup flow with no saved profile using it (`SyncSetupConnector`). Read only by
    /// `UltraModeCoordinator.settingsState`, to keep offering a saved, INACTIVE YourPods account for Ultra only while no
    /// session has answered since launch; never while YourPods is the active profile, whose launch check asks the session. It never seeds the store's advisory,
    /// never turns Ultra on, and is never sent anywhere. Device-only, never a synced key, like `ultraOnlyProfileID`: deliberately
    /// absent from `asProfilePayload()`.
    var lastUltraAdvisory: (isUltra: Bool, account: String)? {
        get {
            access(keyPath: \.lastUltraAdvisory)
            guard let record = defaults.dictionary(forKey: Self.lastUltraAdvisoryKey),
                  let account = record["account"] as? String, let isUltra = record["isUltra"] as? Bool else { return nil }
            return (isUltra, account)
        }
        set {
            withMutation(keyPath: \.lastUltraAdvisory) {
                if let newValue {
                    defaults.set(["account": newValue.account, "isUltra": newValue.isUltra], forKey: Self.lastUltraAdvisoryKey)
                } else {
                    defaults.removeObject(forKey: Self.lastUltraAdvisoryKey)
                }
            }
        }
    }

    /// Removes `lastUltraAdvisory` when it is `account`'s; another account's record is left as it is. The one forget helper:
    /// `UltraStore.forgetRememberedAdvisory(account:)` (a removed profile) and `SyncSetupConnector` (an account that left the setup
    /// flow) both use it, each after checking that no saved YourPods profile still uses that account's session.
    /// - Returns: whether the record was removed.
    @MainActor @discardableResult
    func forgetLastUltraAdvisory(account: String) -> Bool {
        guard let remembered = lastUltraAdvisory, EntitlementStore.isSameAccount(remembered.account, as: account) else { return false }
        lastUltraAdvisory = nil
        return true
    }

    // MARK: - Account tier verdict

    /// Storage key for `proServerVerdict`. An early build named it for the queue, the first
    /// surface that read it, but the value was always the ACCOUNT's verdict. The key
    /// is kept as-is so an install carries its verdict forward without a migration.
    static let proServerVerdictKey = "proQueueServerVerdict"
    static let proSettingsReadGatedKey = "proSettingsReadGated"
    static let proQueueReadGatedKey = "proQueueReadGated"
    /// Which account the verdict and the two 402 memories describe.
    static let proTierAccountKey = "proServerVerdictAccount"

    /// The server's last word on whether this account is Pro — `true` Pro, `false`
    /// free, `nil` not heard yet. `nil` never blocks on its own.
    /// Part of the account's tier memory: it reads `nil` under any other account.
    var proServerVerdict: Bool? {
        get {
            access(keyPath: \.proServerVerdict)
            guard tierMemoryIsForActiveAccount else { return nil }
            return defaults.object(forKey: Self.proServerVerdictKey) as? Bool
        }
        set {
            claimTierMemory(for: activeTierAccount)
            withMutation(keyPath: \.proServerVerdict) {
                if let newValue { defaults.set(newValue, forKey: Self.proServerVerdictKey) }
                else { defaults.removeObject(forKey: Self.proServerVerdictKey) }
            }
        }
    }

    // MARK: Tier memory belongs to one account

    /// The verdict and both 402 memories describe ONE account: the one whose profile was
    /// active, or whose /auth/session answered, when they were written. They apply only
    /// while that account is active. `ProfileSelectionView.activateProfile` switches from
    /// one signed-in profile straight to another, so a free account's `false` would
    /// otherwise stay live under the next account and skip its queue writes until a sync
    /// corrected it. The same account keeps its memory across a relaunch — the verdict is
    /// persisted so a free account does not write the queue between launch and
    /// its first sync — and across its own profiles, because the tier is the account's.
    ///
    /// Scoped by account rather than forgotten on every profile change because sign-in
    /// applies /auth/session BEFORE the new profile is active (`SyncSetupConnector.signIn`):
    /// that verdict is filed under the account signed into, and is live the
    /// moment its profile is activated.
    ///
    /// The account is the profile's `username` — for YourPods, the account email — compared
    /// case-insensitively. Memory with no account (written before this build) belongs to
    /// whichever account is active; with no signed-in profile active, nothing is scoped.
    private var tierMemoryIsForActiveAccount: Bool {
        guard let owner = defaults.string(forKey: Self.proTierAccountKey),
              let active = activeTierAccount else { return true }
        return owner == active
    }

    /// The account tier memory is scoped to: the active profile's username, lowercased.
    var activeTierAccount: String? {
        activeProfile?.username?.lowercased()
    }

    /// The account the Pro sync state this device keeps per wire profile name was written for: the settings merge base
    /// (`claimProfileBase`), the per-podcast confirmed-push record (`PodcastManager.claimPodcastSettingsBase`) and the groups
    /// state and seen record (`PodcastManager.claimGroupsState`). Every account on a device shares the default wire name.
    ///
    /// Keyed by the account's Firebase UID with the server host (`SavedListAccountKey`), never the sign-in name:
    /// an edited username, or a sign-in under a changed email, is the same account and keeps its state; another UID is
    /// another account. The UID is read locally, with no network call.
    enum SyncAccount: Equatable, Sendable {
        /// No YourPods profile is active: nothing is scoped.
        case unscoped
        /// `SavedListAccountKey`: `"<server host>/<Firebase UID>"`.
        case account(String)
        /// A YourPods profile is active, but its Firebase UID cannot be read now (signed out, or the keychain before first
        /// unlock). Never a switch: a step that needs the account claims nothing, pushes nothing and drops nothing this sync.
        case unavailable

        /// The account key, or nil when unscoped or unavailable.
        var key: String? {
            if case .account(let key) = self { return key }
            return nil
        }
    }

    /// The account the active profile's Pro sync state belongs to (`SyncAccount`).
    var activeSyncAccount: SyncAccount {
        guard var profile = activeProfile, profile.profileType == .yourpodsPro, !profile.isLocal else { return .unscoped }
        // The server the Pro client talks to: Edit Profile saves the URL as typed, and `YourPodsProClient` adds a missing scheme.
        profile.baseUrl = profile.baseUrl.map(URLSanitizer.sanitize)
        guard let key = SavedListAccountKey.current(profile: profile, firebaseUID: firebaseUID()) else { return .unavailable }
        return .account(key)
    }

    /// Make the tier memory describe `account`. Another account's memory is dropped first;
    /// memory with no account is adopted only by the account that is active.
    private func claimTierMemory(for account: String?) {
        guard let account else { return }
        let owner = defaults.string(forKey: Self.proTierAccountKey)
        guard owner != account else { return }
        if owner != nil || account != activeTierAccount {
            writeTierMemory(verdict: nil, settingsReadGated: false, queueReadGated: false)
        }
        defaults.set(account, forKey: Self.proTierAccountKey)
    }

    /// Write all three pieces of tier memory, whatever account they are filed under.
    private func writeTierMemory(verdict: Bool?, settingsReadGated: Bool, queueReadGated: Bool) {
        withMutation(keyPath: \.proServerVerdict) {
            if let verdict { defaults.set(verdict, forKey: Self.proServerVerdictKey) }
            else { defaults.removeObject(forKey: Self.proServerVerdictKey) }
        }
        withMutation(keyPath: \.proSettingsReadGated) {
            defaults.set(settingsReadGated, forKey: Self.proSettingsReadGatedKey)
        }
        withMutation(keyPath: \.proQueueReadGated) {
            defaults.set(queueReadGated, forKey: Self.proQueueReadGatedKey)
        }
    }

    /// Whether this account may not write the Pro-only sync surfaces: both settings
    /// PATCHes, the group writes, the notes push and the queue writes.
    /// One gate, because it is one account. It blocks
    /// when the server has said the account is free, or when a Pro read this device
    /// remembers answered 402 (`proSettingsReadGated`, and the queue's
    /// `proQueueReadGated`). An unknown verdict alone never blocks, so a Pro account is
    /// never stalled before /auth/session answers.
    ///
    /// Blocking a write never drops it: every surface leaves the edit dirty, and the first
    /// sync after the account is Pro again sends it.
    var proSyncWritesBlocked: Bool {
        proServerVerdict == false || proSettingsReadGated || proQueueReadGated
    }

    /// Record a server verdict on this account's tier. The sources are /auth/session, a
    /// Pro-only read the server allowed (Pro), and a 402 on any Pro surface (free). A 402
    /// is authoritative even when local state looks Pro. A Pro verdict also
    /// lifts every 402 this device remembers, so a regained account is not held back by a
    /// read it made while free.
    ///
    /// A successful WRITE is never a Pro verdict: the server has accepted both settings
    /// PATCHes from free accounts.
    ///
    /// - Parameter account: the account the verdict describes — /auth/session passes its
    ///   own email, because at sign-in the new profile is not active yet. `nil` means the
    ///   active account (every in-band verdict: the orchestrator and the queue pull).
    func recordProVerdict(isPro: Bool, account: String? = nil) {
        claimTierMemory(for: account?.lowercased() ?? activeTierAccount)
        if isPro {
            writeTierMemory(verdict: true, settingsReadGated: false, queueReadGated: false)
        } else {
            withMutation(keyPath: \.proServerVerdict) {
                defaults.set(false, forKey: Self.proServerVerdictKey)
            }
        }
    }

    /// Forget what the server said about any account's tier. Called on sign-out, so the
    /// next account starts from "not heard yet" and is never blocked by this one's 402s.
    func forgetProVerdict() {
        writeTierMemory(verdict: nil, settingsReadGated: false, queueReadGated: false)
        defaults.removeObject(forKey: Self.proTierAccountKey)
    }

    /// The wire form of a layout document: a JSON-encoded **string**, never a
    /// JSON array.
    ///
    /// `AnyCodableValue` on every build up to and including 26.8 throws on an
    /// array, and that failure is not scoped to the offending key — it fails the
    /// entire `GET /settings/profile` decode, which `ProSyncOrchestrator`
    /// catches and treats as "no server view". One array under `homeSections`
    /// therefore stops a 26.8 device receiving *any* synced setting, while it
    /// carries on pushing its own: indistinguishable on screen from having no
    /// connection. Keeping the payload all-scalar means an older build stores an
    /// opaque value it does not understand and everything else keeps working.
    ///
    /// `.sortedKeys` is mandatory, not cosmetic. A foreign entry is carried as
    /// an `AnyCodableValue.object` — a Swift `Dictionary`, whose iteration order
    /// is randomized per process. Without sorted keys the same document
    /// serializes to different bytes on each launch, so the key reads dirty
    /// against its own base snapshot forever: one PATCH per launch, for as long
    /// as the app is installed, with nothing on screen to show for it.
    static func layoutValue(_ layout: [LayoutItem]) -> AnyCodableValue {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        guard let data = try? encoder.encode(layout.map(\.wireValue)),
              let json = String(data: data, encoding: .utf8) else {
            // Unreachable: every element came out of a JSON decoder or the
            // catalog. An empty document is the safe stand-in — it is a valid
            // layout that reconciles back to the full catalog on read, rather
            // than a malformed value that would read as another client's.
            return .string("[]")
        }
        return .string(json)
    }

    /// Decode a wire layout, or `nil` if it is not one.
    ///
    /// Every element is preserved. An entry this build cannot model — a
    /// non-string `type`, a non-bool `visible`, a non-string `param`, or an
    /// element that is not an object at all — is carried verbatim rather than
    /// skipped or coerced; see `LayoutItem.foreign`. Skipping it would delete
    /// another client's section on the next push, and coercing `param` to `""`
    /// gave two distinct entries one identity, which the reconciler then
    /// collapsed.
    ///
    /// `nil` is still returned when the array does not look like a layout at
    /// all — not one element is an object carrying a string `type`. That is a
    /// value stored under the wrong key rather than another client's layout.
    /// Refusing it is safe for the never-prune invariant precisely because it
    /// prunes nothing: the value is neither adopted locally nor re-pushed, so
    /// whatever the server holds stays exactly as it is.
    ///
    /// Both shapes are accepted. The string is what this build writes; the bare
    /// array is what 26.9 wrote before this change, and those values are already
    /// in real payloads. Dropping
    /// the array path would read every one of them as corruption, and would also
    /// strand the layouts already written if the string writer ever had to be
    /// reverted.
    static func layout(from value: AnyCodableValue?) -> [LayoutItem]? {
        switch value {
        case .some(.string(let json)):
            guard let data = json.data(using: .utf8),
                  let parsed = try? JSONDecoder().decode(AnyCodableValue.self, from: data) else { return nil }
            return layoutItems(from: parsed)
        case .some(let other):
            return layoutItems(from: other)
        case .none:
            return nil
        }
    }

    private static func layoutItems(from value: AnyCodableValue) -> [LayoutItem]? {
        guard case .array(let items) = value else { return nil }
        let looksLikeALayout = items.contains { entry in
            guard case .object(let fields) = entry, case .string? = fields["type"] else { return false }
            return true
        }
        guard items.isEmpty || looksLikeALayout else { return nil }
        return items.map(LayoutItem.init(wire:))
    }

    /// Remove layout keys that must not be transmitted, and report which ones
    /// were removed so the caller can keep the merge base off them.
    ///
    /// Two independent reasons, both silent if missed:
    /// - **Never yet on the wire, and still equal to the seed.** A per-platform
    ///   seed would fracture sync if transmitted: the first device a user opens
    ///   would impose its platform's defaults on the other. So the key stays out
    ///   of the payload while it still equals this platform's seed *and* neither
    ///   the base nor the server has ever carried it.
    ///
    ///   The "never on the wire" half is load-bearing, not belt-and-braces. Once
    ///   the key exists server-side, a local value equal to the seed is a
    ///   deliberate reset — the user restored the defaults by hand — and the
    ///   only way to replace the server's customized array is to send it. An
    ///   unconditional seed strip withholds that push forever while the server's
    ///   stale array wins every pull, silently undoing the reset.
    /// - **Free tier.** Customizing is free, syncing is Pro. The orchestrator
    ///   withholds every settings PATCH from a free account (`proSyncWritesBlocked`),
    ///   and this strip is the layout keys' own second line. It is unconditional:
    ///   a free device must never push a layout.
    ///
    /// - Returns: the payload to `PATCH`, and the keys withheld from it. A
    ///   withheld key was **not sent**, so its base entry must be rolled back —
    ///   see `rollingBackWithheldKeys(_:withheld:base:)`.
    private func strippingUnsyncableLayoutKeys(
        _ push: [String: AnyCodableValue],
        base: [String: AnyCodableValue]?,
        remote: [String: AnyCodableValue]?
    ) -> (push: [String: AnyCodableValue], withheld: Set<String>) {
        var out = push
        var withheld: Set<String> = []
        for key in Self.layoutWireKeys {
            guard out[key] != nil else { continue }
            if proSettingsReadGated {
                out.removeValue(forKey: key)
                withheld.insert(key)
                continue
            }
            // A promoted key never goes out before the user's first deliberate edit — on
            // no entry path, however its push set was built.
            if key == Self.quickActionButtonsWireKey && !quickActionButtonsDeliberatelyEdited {
                Self.logger.debug("Profile sync: withholding quickActionButtons — the row has not been edited since it started syncing")
                out.removeValue(forKey: key)
                withheld.insert(key)
                continue
            }
            let neverOnTheWire = base?[key] == nil && remote?[key] == nil
            if neverOnTheWire, let seed = Self.layoutSeeds[key],
               Self.settingValuesEqual(out[key], Self.layoutValue(seed), forKey: key) {
                out.removeValue(forKey: key)
                withheld.insert(key)
            }
        }
        return (out, withheld)
    }

    /// Moves the base entry of every `omittedUntilPicked` key this device never picked to the server's current value, wherever the
    /// server holds one. An unpicked key is not in `local`, so neither the steady-state loop nor the migration branch's `local`
    /// snapshot carries it, and its base entry would stay at whatever an earlier sync saved (often none). The pre-pass already adopts
    /// a value of the key's own type, which makes the key picked and puts it in `local`, so what is found here is a null or a value of
    /// another type, which the device cannot read. With the base on it, a pick made after this sync is a local change against a
    /// server row that has not moved, and is pushed under every strategy, instead of a both-sides-changed conflict that the
    /// unreadable value wins under `.ask` and `.serverWins`. A key the server does not hold keeps its entry: with no remote value
    /// nothing has changed on that side, so a pick still pushes.
    ///
    /// Pure: it returns a snapshot to SAVE as the base. It never touches a push payload, so nothing is sent for the key.
    private static func followingTheServerForUnpickedKeys(_ snapshot: [String: AnyCodableValue],
                                                          local: [String: AnyCodableValue],
                                                          remote: [String: AnyCodableValue]?) -> [String: AnyCodableValue] {
        guard let remote else { return snapshot }
        var out = snapshot
        for row in omittedUntilPicked where local[row.wireKey] == nil {
            if let serverValue = remote[row.wireKey] { out[row.wireKey] = serverValue }
        }
        return out
    }

    /// Undo a snapshot's advance for every key the strip withheld from the push.
    ///
    /// The base snapshot means "what the server has been told". Saving a value
    /// this device deliberately did not send makes `resolveSettingKey` read the
    /// key as clean on every later cycle, so it is never pushed again — the
    /// customization a free user accumulates is silently dropped at the moment
    /// they upgrade, and a reset-to-seed is quietly reverted by the next pull.
    /// Neither leaves a trace: no error, no conflict, no log.
    ///
    /// A key with no entry in `base` is *removed* rather than defaulted, so it
    /// keeps reading as dirty until it actually goes out.
    private static func rollingBackWithheldKeys(_ snapshot: [String: AnyCodableValue],
                                                withheld: Set<String>,
                                                base: [String: AnyCodableValue]?) -> [String: AnyCodableValue] {
        guard !withheld.isEmpty else { return snapshot }
        var out = snapshot
        for key in withheld {
            if let previous = base?[key] {
                out[key] = previous
            } else {
                out.removeValue(forKey: key)
            }
        }
        return out
    }

    /// Decode and reconcile, falling back to the catalog seed on anything
    /// unreadable. Never traps and never returns an empty array: the app is
    /// invisible during background playback, and a blank Home is how the user
    /// discovers a bug.
    ///
    /// `pinned` has no default: it carries the anti-stranding rule, and
    /// a default would let a call site silently omit it, producing a
    /// well-formed array that strands the user with no way back to the editor.
    ///
    /// The element decode is total (`LayoutItem.init(from:)` never throws for
    /// JSON), so one entry this build cannot read no longer fails the decode of
    /// the array around it and resets the user's whole layout to the seed. Only
    /// a store that is not a JSON array at all still falls back.
    private static func readLayout(from defaults: UserDefaults,
                                   key: String,
                                   catalog: [LayoutItem],
                                   pinned: Set<String>) -> [LayoutItem] {
        guard let data = defaults.data(forKey: key),
              let stored = try? JSONDecoder().decode([LayoutItem].self, from: data) else {
            return LayoutReconciler.reconcile(stored: [], catalog: catalog, pinned: pinned)
        }
        return LayoutReconciler.reconcile(stored: stored, catalog: catalog, pinned: pinned)
    }

    /// See `readLayout` for why `pinned` is required rather than defaulted.
    private static func writeLayout(_ layout: [LayoutItem],
                                    to defaults: UserDefaults,
                                    key: String,
                                    catalog: [LayoutItem],
                                    pinned: Set<String>) {
        let reconciled = LayoutReconciler.reconcile(stored: layout, catalog: catalog, pinned: pinned)
        guard let data = try? JSONEncoder().encode(reconciled) else {
            logger.error("Layout write failed to encode for key \(key, privacy: .public)")
            return
        }
        defaults.set(data, forKey: key)
    }

    // MARK: - P3 — Privacy Preserving Playback
    
    /// Global toggle for P3 (Privacy Preserving Playback).
    /// When enabled, known tracking redirects are stripped from episode URLs. Note this is
    /// URL de-tracking only — it does NOT remove advertising (see `TrackingURLStripper`).
    /// Per-podcast overrides take precedence over this global setting.
    var p3Enabled: Bool {
        get {
            access(keyPath: \.p3Enabled)
            return defaults.bool(forKey: "p3Enabled")
        }
        set {
            withMutation(keyPath: \.p3Enabled) {
                defaults.set(newValue, forKey: "p3Enabled")
            }
        }
    }
    
    /// Global default for Trim Silence. A podcast's own `trimSilence` override
    /// takes precedence; `nil` there means inherit this.
    ///
    /// Note this is the *setting*. It replaces `AudioManager.skipSilenceEnabled`,
    /// which was a runtime-only flag that reset every launch and silently stopped
    /// applying at the next episode.
    var trimSilenceEnabled: Bool {
        get {
            access(keyPath: \.trimSilenceEnabled)
            return defaults.bool(forKey: "trimSilenceEnabled")
        }
        set {
            withMutation(keyPath: \.trimSilenceEnabled) {
                defaults.set(newValue, forKey: "trimSilenceEnabled")
            }
        }
    }

    enum AutoSleepMode: String {
        case minutes, endOfEpisode
    }

    static let sleepTimerAutoDurationRange = 1...480
    private static let sleepTimerAutoClockRange = 0...1439
    private static let autoSleepWireKeys: Set<String> = [
        "sleepTimerAutoEnabled", "sleepTimerAutoStartMinute", "sleepTimerAutoEndMinute",
        "sleepTimerAutoMinutes", "sleepTimerAutoMode",
    ]

    var sleepTimerAutoEnabled: Bool {
        get {
            access(keyPath: \.sleepTimerAutoEnabled)
            return defaults.bool(forKey: "sleepTimerAutoEnabled")
        }
        set {
            withMutation(keyPath: \.sleepTimerAutoEnabled) {
                defaults.set(newValue, forKey: "sleepTimerAutoEnabled")
            }
        }
    }

    var sleepTimerAutoStartMinute: Int {
        get {
            access(keyPath: \.sleepTimerAutoStartMinute)
            return defaults.object(forKey: "sleepTimerAutoStartMinute") as? Int ?? 22 * 60
        }
        set {
            setAutoSleepInteger(newValue, key: "sleepTimerAutoStartMinute", range: Self.sleepTimerAutoClockRange,
                                keyPath: \.sleepTimerAutoStartMinute)
        }
    }

    var sleepTimerAutoEndMinute: Int {
        get {
            access(keyPath: \.sleepTimerAutoEndMinute)
            return defaults.object(forKey: "sleepTimerAutoEndMinute") as? Int ?? 7 * 60
        }
        set {
            setAutoSleepInteger(newValue, key: "sleepTimerAutoEndMinute", range: Self.sleepTimerAutoClockRange,
                                keyPath: \.sleepTimerAutoEndMinute)
        }
    }

    var sleepTimerAutoMinutes: Int {
        get {
            access(keyPath: \.sleepTimerAutoMinutes)
            return defaults.object(forKey: "sleepTimerAutoMinutes") as? Int ?? 30
        }
        set {
            setAutoSleepInteger(newValue, key: "sleepTimerAutoMinutes", range: Self.sleepTimerAutoDurationRange,
                                keyPath: \.sleepTimerAutoMinutes)
        }
    }

    var sleepTimerAutoMode: AutoSleepMode {
        get { sleepTimerAutoModeRaw.flatMap(AutoSleepMode.init(rawValue:)) ?? .minutes }
        set { sleepTimerAutoModeRaw = newValue.rawValue }
    }

    private var sleepTimerAutoModeRaw: String? {
        get {
            access(keyPath: \.sleepTimerAutoModeRaw)
            return defaults.string(forKey: "sleepTimerAutoMode")
        }
        set {
            withMutation(keyPath: \.sleepTimerAutoModeRaw) {
                defaults.set(newValue, forKey: "sleepTimerAutoMode")
            }
        }
    }

    private func setAutoSleepInteger(_ value: Int, key: String, range: ClosedRange<Int>,
                                     keyPath: KeyPath<SettingsManager, Int>) {
        guard range.contains(value) else { return }
        withMutation(keyPath: keyPath) { defaults.set(value, forKey: key) }
    }

    /// The wire key of `playlistSkipFinished`. Held in this one place: the name may still change once the server's
    /// settings-key list records it.
    static let playlistSkipFinishedWireKey = "playlistSkipFinished"

    /// "Finished Episodes in Playlists": what playing or adding a playlist does with its finished
    /// episodes. `false`, the default, is Play Again: each is marked unplayed and queued (`SavedListQueueRunner`). `true` is Skip:
    /// they are left out. Local on every tier, since every tier has playlists; synced as a global Pro setting.
    ///
    /// A row of `omittedUntilPicked`, stored under its wire key: absent from `asProfilePayload()` until the listener picks it here
    /// or a Bool arrives. The server holds a value that is not a JSON bool verbatim and reads it as Play Again; this build has no verbatim hold for a Bool (`heldEnumWireKeys` holds the enum strings), so such a
    /// value un-picks the key here, it reads as Play Again, and nothing is pushed until the listener changes it here.
    var playlistSkipFinished: Bool {
        get {
            access(keyPath: \.playlistSkipFinished)
            return defaults.bool(forKey: Self.playlistSkipFinishedWireKey)
        }
        set {
            withMutation(keyPath: \.playlistSkipFinished) {
                defaults.set(newValue, forKey: Self.playlistSkipFinishedWireKey)
            }
        }
    }

    /// Global default for Volume Boost. A podcast's own `volumeBoost` override
    /// takes precedence; `nil` there means inherit this.
    var volumeBoostEnabled: Bool {
        get {
            access(keyPath: \.volumeBoostEnabled)
            return defaults.bool(forKey: "volumeBoostEnabled")
        }
        set {
            withMutation(keyPath: \.volumeBoostEnabled) {
                defaults.set(newValue, forKey: "volumeBoostEnabled")
            }
        }
    }

    /// Global default for Voice Boost. A podcast's own
    /// `voiceBoost` override takes precedence; `nil` there means inherit this.
    var voiceBoostEnabled: Bool {
        get {
            access(keyPath: \.voiceBoostEnabled)
            return defaults.bool(forKey: "voiceBoostEnabled")
        }
        set {
            withMutation(keyPath: \.voiceBoostEnabled) {
                defaults.set(newValue, forKey: "voiceBoostEnabled")
            }
        }
    }

    /// Global default for Normalize Loudness. A podcast's own
    /// `normalizeLoudness` override takes precedence; `nil` there means inherit this.
    var normalizeLoudnessEnabled: Bool {
        get {
            access(keyPath: \.normalizeLoudnessEnabled)
            return defaults.bool(forKey: "normalizeLoudnessEnabled")
        }
        set {
            withMutation(keyPath: \.normalizeLoudnessEnabled) {
                defaults.set(newValue, forKey: "normalizeLoudnessEnabled")
            }
        }
    }

    /// The four audio effects' global defaults, as `AudioEffectSelection.resolve`
    /// takes them.
    var globalAudioEffects: AudioEffectSelection {
        AudioEffectSelection(trimSilence: trimSilenceEnabled, volumeBoost: volumeBoostEnabled,
                             voiceBoost: voiceBoostEnabled, normalizeLoudness: normalizeLoudnessEnabled)
    }

    var saveGPodderPassword: Bool {
        get {
            access(keyPath: \.saveGPodderPassword)
            return defaults.bool(forKey: "saveGPodderPassword")
        }
        set {
            withMutation(keyPath: \.saveGPodderPassword) {
                defaults.set(newValue, forKey: "saveGPodderPassword")
            }
        }
    }
    
    // MARK: - YourPods Ultra (synced)

    /// Which transcript opens first when an episode has both Ultra's and the publisher's. Wire key
    /// `ultraTranscriptSource`, `"ultra"` or `"publisher"`. `nil` = unset, which every reader resolves
    /// to `"ultra"`. Any other string is stored exactly as received and re-emitted unchanged by
    /// `asProfilePayload()`: a later build may add a third value, and this build must never rewrite it. The readers
    /// (`UltraSourceResolver.value`) take only the words the key knows, so an unknown word reads as unset. A server null or a
    /// value that is not a string un-picks the key.
    /// Does nothing for an account without the Ultra flag; it stays stored.
    var ultraTranscriptSourceRaw: String? {
        get {
            access(keyPath: \.ultraTranscriptSourceRaw)
            return defaults.string(forKey: "ultraTranscriptSource")
        }
        set {
            withMutation(keyPath: \.ultraTranscriptSourceRaw) {
                defaults.set(newValue, forKey: "ultraTranscriptSource")
            }
        }
    }

    /// As `ultraTranscriptSourceRaw`, for chapters (`ultraChaptersSource`).
    var ultraChaptersSourceRaw: String? {
        get {
            access(keyPath: \.ultraChaptersSourceRaw)
            return defaults.string(forKey: "ultraChaptersSource")
        }
        set {
            withMutation(keyPath: \.ultraChaptersSourceRaw) {
                defaults.set(newValue, forKey: "ultraChaptersSource")
            }
        }
    }

    /// `false` (default): the client asks the user to confirm before spending allowance. `true`: one
    /// activation unlocks. Global only: there is no per-podcast override. Plain Bool on the wire.
    /// Nothing stored means this device never picked it: it reads `false` and `asProfilePayload()` omits the key, so the
    /// default is never sent over another client's choice. Any write, `false` included, is a pick; a server null or a value that is
    /// not a Bool un-picks it (the web reads `=== true`, so anything else is off).
    var ultraInstantUnlock: Bool {
        get {
            access(keyPath: \.ultraInstantUnlock)
            return defaults.bool(forKey: "ultraInstantUnlock")
        }
        set {
            withMutation(keyPath: \.ultraInstantUnlock) {
                defaults.set(newValue, forKey: "ultraInstantUnlock")
            }
        }
    }

    /// Show the Ultra allowance ring in the app's chrome. Wire `ultraGauge`, a plain Bool,
    /// default `false`, global only. Nothing stored means this device never picked it: it reads `false` and `asProfilePayload()`
    /// omits the key, so the default is never sent over another client's choice. Any write, `false` included, is a pick; a server
    /// null or a value that is not a Bool un-picks it (absent, null or another type reads `false` and is never rewritten).
    var ultraGauge: Bool {
        get {
            access(keyPath: \.ultraGauge)
            return defaults.bool(forKey: "ultraGauge")
        }
        set {
            withMutation(keyPath: \.ultraGauge) {
                defaults.set(newValue, forKey: "ultraGauge")
            }
        }
    }

    /// The Ultra sponsors block's collapsed state on the episode screen ("Sponsors heard in this episode"). Wire
    /// `ultraSponsorsCollapsed`, a plain Bool, default `false` (expanded), global only. Nothing stored means this device never
    /// picked it: it reads `false` and `asProfilePayload()` omits the key, so the default is never sent over another client's
    /// choice. Any write, `false` included, is a pick; a server null or a value that is not a Bool un-picks it.
    var ultraSponsorsCollapsed: Bool {
        get {
            access(keyPath: \.ultraSponsorsCollapsed)
            return defaults.bool(forKey: "ultraSponsorsCollapsed")
        }
        set {
            withMutation(keyPath: \.ultraSponsorsCollapsed) {
                defaults.set(newValue, forKey: "ultraSponsorsCollapsed")
            }
        }
    }

    /// Show "Later in the episode" at a topic's jump, and announce it. Wire `ultraTopicJumpNote`, default
    /// `true`: an absent key reads `true`, so a bare `defaults.bool(forKey:)` would be wrong.
    /// Global only, no per-podcast override. Unpicked, it is omitted from `asProfilePayload()`; any write is a pick, and a
    /// server null or a value that is not a Bool un-picks it (the web reads `!== false`, so anything but `false` is on).
    var ultraTopicJumpNote: Bool {
        get {
            access(keyPath: \.ultraTopicJumpNote)
            return defaults.object(forKey: "ultraTopicJumpNote") as? Bool ?? true
        }
        set {
            withMutation(keyPath: \.ultraTopicJumpNote) {
                defaults.set(newValue, forKey: "ultraTopicJumpNote")
            }
        }
    }

    /// Play the chime at a topic's jump. Wire `ultraTopicJumpSound`, default `true`; absent reads `true`.
    /// Unpicked, it is omitted from `asProfilePayload()`; any write is a pick, and a server null or a value that is not a
    /// Bool un-picks it (the web reads `!== false`, so anything but `false` is on).
    var ultraTopicJumpSound: Bool {
        get {
            access(keyPath: \.ultraTopicJumpSound)
            return defaults.object(forKey: "ultraTopicJumpSound") as? Bool ?? true
        }
        set {
            withMutation(keyPath: \.ultraTopicJumpSound) {
                defaults.set(newValue, forKey: "ultraTopicJumpSound")
            }
        }
    }

    /// What Next does during a topic. Wire `ultraTopicNext`, `"part"` or `"item"`. `nil` = unset, which
    /// `ultraTopicNextLeavesTopic` reads as `"part"`. Any other string is stored exactly as received and
    /// re-emitted unchanged by `asProfilePayload()`, like `ultraTranscriptSourceRaw`: a later build may add
    /// a word, and this build must never rewrite it. A server null or a value that is not a string un-picks it. While `nil` the key is omitted from `asProfilePayload()`
    /// so the default word is never sent over another client's choice; any write, `"part"` included, is a pick.
    var ultraTopicNextRaw: String? {
        get {
            access(keyPath: \.ultraTopicNextRaw)
            return defaults.string(forKey: "ultraTopicNext")
        }
        set {
            withMutation(keyPath: \.ultraTopicNextRaw) {
                defaults.set(newValue, forKey: "ultraTopicNext")
            }
        }
    }

    /// `true` when Next should leave the topic for the next Up Next item (the word `"item"`). Any other word,
    /// or unset, means the next part of the topic.
    var ultraTopicNextLeavesTopic: Bool { ultraTopicNextRaw == "item" }

    // MARK: - Translation

    /// The language Translate makes, as the listener (or another client) wrote it. Wire `translateTargetLanguage`, a BCP-47 tag.
    /// `nil` = unset: readers fall back to the device's language. Any stored string is a pick, whatever wrote it, and it is stored
    /// exactly as received: the web's one-time prompt may write a bare tag, a region tag (`de-DE`) is stripped only by the reader
    /// (`TranslationLanguage.target`), and this build never rewrites it. While `nil` the key is omitted from `asProfilePayload()`
    /// so the default is never sent over another client's choice and no null is ever sent; any write is a pick, and a server
    /// null or a value that is not a string un-picks it.
    var translateTargetLanguageRaw: String? {
        get {
            access(keyPath: \.translateTargetLanguageRaw)
            return defaults.string(forKey: "translateTargetLanguage")
        }
        set {
            withMutation(keyPath: \.translateTargetLanguageRaw) {
                defaults.set(newValue, forKey: "translateTargetLanguage")
            }
        }
    }

    /// Always translate. Wire `translateAuto`, default `false`: translate an episode's text when it is opened and no current
    /// translation exists. Only a JSON boolean is adopted; any other type reads as the default `false`, like a null, and is
    /// never written back to the server. Unpicked, it is omitted from `asProfilePayload()`, so the default `false` never
    /// overwrites a `true` the listener set on the web; any write, `false` included, is a pick, and a server null or a value of
    /// another type un-picks it.
    var translateAuto: Bool {
        get {
            access(keyPath: \.translateAuto)
            return defaults.bool(forKey: "translateAuto")
        }
        set {
            withMutation(keyPath: \.translateAuto) {
                defaults.set(newValue, forKey: "translateAuto")
            }
        }
    }

    // MARK: - App Settings
    
    var defaultStartPage: String {
        get {
            access(keyPath: \.defaultStartPage)
            return defaults.string(forKey: "defaultStartPage") ?? "home"
        }
        set {
            withMutation(keyPath: \.defaultStartPage) {
                defaults.set(newValue, forKey: "defaultStartPage")
            }
        }
    }

    // MARK: - Library View Preferences

    var libraryLens: LibraryLens {
        get {
            access(keyPath: \.libraryLens)
            return LibraryLens(rawValue: defaults.string(forKey: "libraryLens") ?? "") ?? .podcasts
        }
        set {
            withMutation(keyPath: \.libraryLens) {
                defaults.set(newValue.rawValue, forKey: "libraryLens")
            }
        }
    }

    /// The Library's filter chip, remembered across launches. Device-local: it is not
    /// in `asProfilePayload()`. An unknown stored value reads as All and is not rewritten, so a
    /// later build's new case survives a downgrade.
    var libraryFilter: LibraryView.LibraryFilter {
        get {
            access(keyPath: \.libraryFilter)
            return LibraryView.LibraryFilter(rawValue: defaults.string(forKey: "libraryFilter") ?? "") ?? .all
        }
        set {
            withMutation(keyPath: \.libraryFilter) {
                defaults.set(newValue.rawValue, forKey: "libraryFilter")
            }
        }
    }

    var libraryEpisodeArrangement: EpisodeArrangement {
        get {
            access(keyPath: \.libraryEpisodeArrangement)
            return EpisodeArrangement(rawValue: defaults.string(forKey: "libraryEpisodeArrangement") ?? "") ?? .newest
        }
        set {
            withMutation(keyPath: \.libraryEpisodeArrangement) {
                defaults.set(newValue.rawValue, forKey: "libraryEpisodeArrangement")
            }
        }
    }

    /// How the Library orders subscribed podcasts.
    ///
    /// Device-local by design, and registered as device-local with the server
    /// alongside its `libraryViewStore` siblings on web.
    /// Defaults to `.custom` so an existing user's hand-built drag order is what
    /// they still see after updating — changing the default would silently
    /// reorder the library of everyone who ever dragged a podcast.
    var librarySortOrder: LibrarySortOrder {
        get {
            access(keyPath: \.librarySortOrder)
            return LibrarySortOrder(rawValue: defaults.string(forKey: "librarySortOrder") ?? "") ?? .custom
        }
        set {
            withMutation(keyPath: \.librarySortOrder) {
                defaults.set(newValue.rawValue, forKey: "librarySortOrder")
            }
        }
    }

    /// How the Downloads screen groups downloaded episodes.
    ///
    /// Device-local, same as `librarySortOrder`. Defaults to `.podcast`, which
    /// is what the screen did unconditionally before the toggle existed — so the
    /// setting's arrival changes nothing until a user chooses otherwise.
    var downloadsGrouping: DownloadsGrouping {
        get {
            access(keyPath: \.downloadsGrouping)
            return DownloadsGrouping(rawValue: defaults.string(forKey: "downloadsGrouping") ?? "") ?? .podcast
        }
        set {
            withMutation(keyPath: \.downloadsGrouping) {
                defaults.set(newValue.rawValue, forKey: "downloadsGrouping")
            }
        }
    }

    /// The download storage limit in bytes; 0 is Off . Device-local:
    /// never synced.
    var downloadStorageLimitBytes: Int64 {
        get {
            access(keyPath: \.downloadStorageLimitBytes)
            return Int64(defaults.integer(forKey: "downloadStorageLimitBytes"))
        }
        set {
            withMutation(keyPath: \.downloadStorageLimitBytes) {
                defaults.set(Int(newValue), forKey: "downloadStorageLimitBytes")
            }
        }
    }

    /// The Storage Limit choices: Off, then 1, 2, 5, 10 and 20 GB, using the decimal units the
    /// system shows storage in.
    static let downloadStorageLimitChoices: [Int64] = [0, 1_000_000_000, 2_000_000_000, 5_000_000_000,
                                                       10_000_000_000, 20_000_000_000]

    var episodeSwipeLeading: EpisodeSwipeAction {
        get {
            access(keyPath: \.episodeSwipeLeading)
            return EpisodeSwipeAction(rawValue: defaults.string(forKey: "episodeSwipeLeading") ?? "") ?? .playNext
        }
        set {
            withMutation(keyPath: \.episodeSwipeLeading) {
                defaults.set(newValue.rawValue, forKey: "episodeSwipeLeading")
            }
        }
    }

    var episodeSwipeTrailing: EpisodeSwipeAction {
        get {
            access(keyPath: \.episodeSwipeTrailing)
            return EpisodeSwipeAction(rawValue: defaults.string(forKey: "episodeSwipeTrailing") ?? "") ?? .addToQueue
        }
        set {
            withMutation(keyPath: \.episodeSwipeTrailing) {
                defaults.set(newValue.rawValue, forKey: "episodeSwipeTrailing")
            }
        }
    }

    // MARK: - Active Profile
    
    var activeProfileId: String? {
        get {
            access(keyPath: \.activeProfileId)
            return defaults.string(forKey: "activeProfileId")
        }
        set {
            withMutation(keyPath: \.activeProfileId) {
                defaults.set(newValue, forKey: "activeProfileId")
            }
        }
    }
    
    // MARK: - Vault Mode Detection
    
    /// True when the active profile is a Vault Mode (on-device, no sync) profile.
    /// Used to suppress network-related UI when there's no server dependency.
    var isVaultMode: Bool {
        // Tracks the key every profile switch and promotion mutates: nothing ever mutates `\.isVaultMode` itself.
        access(keyPath: \.activeProfileId)
        guard let activeId = defaults.string(forKey: "activeProfileId"),
              let data = defaults.data(forKey: "serverProfiles"),
              let active = ServerProfile.decodeSavedList(data).first(where: { $0.id == activeId }) else {
            return false
        }
        return active.isLocal
    }
    
    /// The currently active profile, if any.
    var activeProfile: ServerProfile? {
        access(keyPath: \.activeProfileId)
        guard let activeId = defaults.string(forKey: "activeProfileId"),
              let data = defaults.data(forKey: "serverProfiles") else {
            return nil
        }
        return ServerProfile.decodeSavedList(data).first(where: { $0.id == activeId })
    }
    
    // MARK: - Onboarding
    
    /// Whether onboarding is done. Every writer goes through this setter (the onboarding cover and the profile sheet's Done), so it
    /// is where a fresh install marks its own version as seen: on false → true with no readable What's New marker, the marker is written
    /// first (`WhatsNewVisibility.markerWhenOnboardingCompletes`), so no observer of the flag sees an onboarded install without it.
    /// Writing true again never marks: an updater already onboarded must still see the highlights.
    var hasCompletedOnboarding: Bool {
        get {
            access(keyPath: \.hasCompletedOnboarding)
            return defaults.bool(forKey: "hasCompletedOnboarding")
        }
        set {
            if newValue, !defaults.bool(forKey: "hasCompletedOnboarding") {
                if let marker = WhatsNewVisibility.markerWhenOnboardingCompletes(
                    currentVersion: marketingVersion, lastSeenVersion: defaults.string(forKey: "whatsNewLastSeenVersion")) {
                    whatsNewLastSeenVersion = marker
                    Self.logger.notice("⟦WHATSNEW⟧ onboarding complete: marked \(marker, privacy: .public) as seen")
                } else {
                    Self.logger.debug("⟦WHATSNEW⟧ onboarding complete: a readable What's New marker is already there, or this build's version can't be read; nothing stamped")
                }
            }
            withMutation(keyPath: \.hasCompletedOnboarding) {
                defaults.set(newValue, forKey: "hasCompletedOnboarding")
            }
        }
    }

    // MARK: - Get started checklist (device-local)

    private static let getStartedLogger = Logger(subsystem: "com.yourpods", category: "getStarted")
    private static let getStartedStatusKey = "getStartedStatus"
    private static let getStartedHandTicksKey = "getStartedHandTicks"
    private static let getStartedSawExampleKey = "getStartedSawExample"
    private static let getStartedSawEverywhereKey = "getStartedSawEverywhere"
    private static let hasEverPlayedKey = "hasEverPlayed"
    private static let hasEverPlayedCheckedKey = "hasEverPlayedChecked"

    /// The "Get started" card's record. Device-local like `hasCompletedOnboarding`: none of its keys is in `asProfilePayload()`.
    ///
    /// Each field is its own `UserDefaults` entry, so a bad value in one can't revive the card. An absent status reads as
    /// `.unknown`; a present one that isn't a known word reads as `.hidden` (a card nobody can explain stays closed); a hand tick
    /// that names no step is dropped.
    var getStarted: GetStartedRecord {
        get {
            access(keyPath: \.getStarted)
            return readGetStarted()
        }
        set {
            withMutation(keyPath: \.getStarted) {
                defaults.set(newValue.status.rawValue, forKey: Self.getStartedStatusKey)
                defaults.set(newValue.handTicks.map(\.rawValue).sorted(), forKey: Self.getStartedHandTicksKey)
                defaults.set(newValue.sawExample, forKey: Self.getStartedSawExampleKey)
                defaults.set(newValue.sawEverywhere, forKey: Self.getStartedSawEverywhereKey)
            }
        }
    }

    /// Reads the record without registering an observation, so the mutators below can compare before they write.
    private func readGetStarted() -> GetStartedRecord {
        let status: GetStartedRecord.Status
        if defaults.object(forKey: Self.getStartedStatusKey) == nil {
            status = .unknown
        } else if let word = defaults.string(forKey: Self.getStartedStatusKey), let known = GetStartedRecord.Status(rawValue: word) {
            status = known
        } else {
            status = .hidden
        }
        let ticks = (defaults.stringArray(forKey: Self.getStartedHandTicksKey) ?? []).compactMap(GetStartedStepID.init(rawValue:))
        return GetStartedRecord(status: status,
                                handTicks: Set(ticks),
                                sawExample: defaults.bool(forKey: Self.getStartedSawExampleKey),
                                sawEverywhere: defaults.bool(forKey: Self.getStartedSawEverywhereKey))
    }

    /// Turns the card on for a listener whose onboarding is done. Only `unknown` → `active`; never revives a hidden card.
    /// Writes the status key alone, and nothing when the record doesn't change.
    func activateGetStartedIfEligible() {
        let current = readGetStarted()
        let next = current.activatedIfEligible(hasCompletedOnboarding: defaults.bool(forKey: "hasCompletedOnboarding"))
        guard next.status != current.status else {
            Self.getStartedLogger.debug("⟦GETSTARTED⟧ activation skipped: status stays \(current.status.rawValue, privacy: .public)")
            return
        }
        withMutation(keyPath: \.getStarted) {
            defaults.set(next.status.rawValue, forKey: Self.getStartedStatusKey)
        }
        Self.getStartedLogger.notice("⟦GETSTARTED⟧ activated")
    }

    /// Records that the Ultra example was opened. Writes only when not already set.
    func markGetStartedSawExample() {
        guard !defaults.bool(forKey: Self.getStartedSawExampleKey) else {
            Self.getStartedLogger.debug("⟦GETSTARTED⟧ saw-example already set")
            return
        }
        withMutation(keyPath: \.getStarted) {
            defaults.set(true, forKey: Self.getStartedSawExampleKey)
        }
    }

    /// Records that the "Listen everywhere" sheet was opened. Writes only when not already set.
    func markGetStartedSawEverywhere() {
        guard !defaults.bool(forKey: Self.getStartedSawEverywhereKey) else {
            Self.getStartedLogger.debug("⟦GETSTARTED⟧ saw-everywhere already set")
            return
        }
        withMutation(keyPath: \.getStarted) {
            defaults.set(true, forKey: Self.getStartedSawEverywhereKey)
        }
    }

    /// `true` once the played latch is set; else `nil` until the one-time listening check has answered; else `false`.
    /// The latch wins over the check: a listener who has played is never told otherwise.
    var hasEverPlayed: Bool? {
        access(keyPath: \.hasEverPlayed)
        if defaults.bool(forKey: Self.hasEverPlayedKey) { return true }
        return defaults.bool(forKey: Self.hasEverPlayedCheckedKey) ? false : nil
    }

    /// Sets the played latch on the first play. A no-op (no write) once it is set.
    func recordPlaybackStarted() {
        guard !defaults.bool(forKey: Self.hasEverPlayedKey) else {
            Self.getStartedLogger.debug("⟦GETSTARTED⟧ played latch already set")
            return
        }
        withMutation(keyPath: \.hasEverPlayed) {
            defaults.set(true, forKey: Self.hasEverPlayedKey)
        }
    }

    /// Records the one-time listening check's answer (a found listen sets the latch). Never clears a set latch, and writes
    /// nothing when the answer changes nothing.
    func recordListeningCheck(found: Bool) {
        guard !defaults.bool(forKey: Self.hasEverPlayedKey) else {
            Self.getStartedLogger.debug("⟦GETSTARTED⟧ listening check ignored: the latch is already set")
            return
        }
        guard found || !defaults.bool(forKey: Self.hasEverPlayedCheckedKey) else {
            Self.getStartedLogger.debug("⟦GETSTARTED⟧ listening check ignored: already answered")
            return
        }
        withMutation(keyPath: \.hasEverPlayed) {
            if found { defaults.set(true, forKey: Self.hasEverPlayedKey) }
            defaults.set(true, forKey: Self.hasEverPlayedCheckedKey)
        }
    }

    /// Whether a Firebase user is signed in now. Read live from Firebase; a reader is told of a change only through
    /// `firebaseUserDidChange()`, which the app's auth-state relay calls.
    var hasSignedInFirebaseUser: Bool {
        access(keyPath: \.hasSignedInFirebaseUser)
        return firebaseUID() != nil
    }

    /// The signed-in Firebase user changed (the app's auth-state listener heard it): tells every reader of
    /// `hasSignedInFirebaseUser`, so a sign-out that changes no other setting (Delete My Account for a profile that is not the active
    /// one, a sign-out the Firebase SDK forces) still closes the What's New fetch gate on screen at once.
    func firebaseUserDidChange() {
        withMutation(keyPath: \.hasSignedInFirebaseUser) {}
    }

    // MARK: - Tips (device-local)

    private static let tipsLogger = Logger(subsystem: "com.yourpods", category: "tips")
    private static let tipsEnabledKey = "tipsEnabled"
    private static let tipsResetPendingKey = "tipsResetPending"
    private static let tipShowingLedgerKey = "tipShowingLedger"
    /// The ledger as decoded from `defaults`, nil until the first read. Tip rows read the ledger from bodies that re-render
    /// twice a second while audio plays, so only the first read touches `UserDefaults` and decodes; the setter, the only
    /// writer of the key, keeps it current.
    @ObservationIgnored private let tipShowingLedgerMemo = OSAllocatedUnfairLock<TipShowingLedger?>(initialState: nil)

    /// Whether contextual tips may appear. On until the listener turns it off (Settings → About → Show Tips, or "Don't Show Tips"
    /// on a tip). An absent key reads `true`: unlike the other flags here, `false` is the choice, not the default.
    ///
    /// Device-local, one value per install: it is not in `asProfilePayload()` and no key carries a profile id.
    var tipsEnabled: Bool {
        get {
            access(keyPath: \.tipsEnabled)
            return defaults.object(forKey: Self.tipsEnabledKey) as? Bool ?? true
        }
        set {
            guard newValue != tipsEnabled else { return }
            withMutation(keyPath: \.tipsEnabled) { defaults.set(newValue, forKey: Self.tipsEnabledKey) }
        }
    }

    /// Set by "Show Tips Again": TipKit's datastore can only be reset before it is configured, so the next launch resets it
    /// and clears this. Device-local.
    var tipsResetPending: Bool {
        get {
            access(keyPath: \.tipsResetPending)
            return defaults.bool(forKey: Self.tipsResetPendingKey)
        }
        set {
            guard newValue != tipsResetPending else { return }
            withMutation(keyPath: \.tipsResetPending) { defaults.set(newValue, forKey: Self.tipsResetPendingKey) }
        }
    }

    /// The days each tip was shown on, stored as JSON `Data` under one key. An absent value, or one that doesn't decode, reads
    /// as `.empty`: a ledger nobody can read is a fresh start, never a crash. Device-local.
    var tipShowingLedger: TipShowingLedger {
        get {
            access(keyPath: \.tipShowingLedger)
            return readTipShowingLedger()
        }
        set {
            guard newValue != readTipShowingLedger() else { return }
            guard let data = try? JSONEncoder().encode(newValue) else {
                Self.tipsLogger.error("⟦TIPS⟧ the showing ledger could not be encoded; nothing was written")
                return
            }
            withMutation(keyPath: \.tipShowingLedger) {
                defaults.set(data, forKey: Self.tipShowingLedgerKey)
                tipShowingLedgerMemo.withLock { $0 = newValue }
            }
        }
    }

    /// Reads the ledger without registering an observation, so the setter can compare before it writes: from the memo once
    /// loaded, so no read after the first touches `UserDefaults` or decodes.
    private func readTipShowingLedger() -> TipShowingLedger {
        if let memo = tipShowingLedgerMemo.withLock({ $0 }) { return memo }
        let loaded = loadTipShowingLedger()
        // A write that landed while this one loaded wins: it is newer than what was loaded.
        return tipShowingLedgerMemo.withLock { memo in
            if let memo { return memo }
            memo = loaded
            return loaded
        }
    }

    /// The ledger from `defaults`. A blob that does not decode is removed (it reads as `.empty` either way), so it logs one
    /// error, not one per read. A plain `defaults` write: this runs inside view bodies, where a mutation must not be posted.
    private func loadTipShowingLedger() -> TipShowingLedger {
        guard let data = defaults.data(forKey: Self.tipShowingLedgerKey) else { return .empty }
        guard let ledger = try? JSONDecoder().decode(TipShowingLedger.self, from: data) else {
            Self.tipsLogger.error("⟦TIPS⟧ the stored showing ledger does not decode; cleared, reading it as empty")
            defaults.removeObject(forKey: Self.tipShowingLedgerKey)
            return .empty
        }
        return ledger
    }

    // MARK: - Translation disclosure

    /// Languages whose AI-translation disclosure the user has already seen.
    ///
    /// Once **per language**, not once ever. Switching from German to Italian
    /// means being shown a translation nobody has warned you about, and the
    /// German sheet you dismissed was written in German — a language you may
    /// not have been reading at the time.
    ///
    /// Deliberately not synced: it is about this install's first impression of
    /// each language, and a second device set to a different language should
    /// still say it.
    var translationDisclosureSeenLanguages: Set<String> {
        get {
            access(keyPath: \.translationDisclosureSeenLanguages)
            return Set(defaults.stringArray(forKey: "translationDisclosureSeenLanguages") ?? [])
        }
        set {
            withMutation(keyPath: \.translationDisclosureSeenLanguages) {
                defaults.set(Array(newValue).sorted(), forKey: "translationDisclosureSeenLanguages")
            }
        }
    }

    /// Records that this language's disclosure has been shown and dismissed.
    func markTranslationDisclosureSeen(for language: String) {
        translationDisclosureSeenLanguages.insert(language)
    }

    // MARK: - YourPods Pro: Profile Sync

    /// Whether the first profile pull for this `profileName` has been applied.
    ///
    /// The guard is per-profile-name so switching profiles or adding a second
    /// device correctly re-pulls defaults from the server on first connect.
    func proFirstSyncCompleted(profileName: String) -> Bool {
        defaults.bool(forKey: "proFirstSyncCompleted_\(profileName)")
    }

    /// Mark the first profile pull as complete for `profileName`.
    func markProFirstSyncCompleted(profileName: String) {
        defaults.set(true, forKey: "proFirstSyncCompleted_\(profileName)")
        defaults.removeObject(forKey: Self.proFirstReconcileOwedAfterSwitchKey(profileName: profileName))
    }

    /// Set when `claimProfileBase` dropped another account's base, until this account's first reconcile completes
    /// (`markProFirstSyncCompleted`): while it is set, a read that fails or answers 402 pushes nothing and seeds nothing,
    /// and the first read that lands takes the account's value for every key both hold, whatever the strategy.
    private static func proFirstReconcileOwedAfterSwitchKey(profileName: String) -> String {
        "proFirstReconcileOwedAfterSwitch_\(profileName)"
    }

    /// Storage key for the account (`activeSyncAccount`) the merge base and first-sync flag of `profileName` describe.
    private static func proSettingsBaseAccountKey(profileName: String) -> String { "proSettingsBaseAccount_\(profileName)" }

    /// Storage key for "the global step dropped another account's base since the per-podcast step last claimed".
    private static func podcastSettingsAccountChangedKey(profileName: String) -> String {
        "proPodcastSettingsAccountChanged_\(profileName)"
    }

    /// Whether the global step dropped another account's base (`claimProfileBase`) since the per-podcast step last claimed its
    /// record (`PodcastManager.claimPodcastSettingsBase`, which then treats an unowned record as another account's). The background
    /// path runs the global step alone, so a switch can reach the global base while the per-podcast record still has no owner.
    func podcastSettingsAccountChangePending(profileName: String) -> Bool {
        defaults.bool(forKey: Self.podcastSettingsAccountChangedKey(profileName: profileName))
    }

    /// The per-podcast step has claimed its record with the pending account change in hand.
    func clearPodcastSettingsAccountChange(profileName: String) {
        defaults.removeObject(forKey: Self.podcastSettingsAccountChangedKey(profileName: profileName))
    }

    /// Storage key for the values carried from another account: the keys only
    /// the device held on this account's first successful read after a switch, recorded in this account's merge base at their
    /// local value WITHOUT being sent. Key to value.
    private static func proSettingsCarriedKey(profileName: String) -> String { "proSettingsCarriedFromAnotherAccount_\(profileName)" }

    private func loadCarriedSettings(profileName: String) -> [String: AnyCodableValue] {
        guard let data = defaults.data(forKey: Self.proSettingsCarriedKey(profileName: profileName)) else { return [:] }
        return (try? JSONDecoder().decode([String: AnyCodableValue].self, from: data)) ?? [:]
    }

    private func saveCarriedSettings(_ carried: [String: AnyCodableValue], profileName: String) {
        let key = Self.proSettingsCarriedKey(profileName: profileName)
        guard !carried.isEmpty, let data = try? JSONEncoder().encode(carried) else {
            defaults.removeObject(forKey: key)
            return
        }
        defaults.set(data, forKey: key)
    }

    /// Whether `key`'s base entry is a value carried from another account that was never sent: the base still holds exactly the
    /// carried value (a confirmed push or an adopted server value replaces it, which ends the carry). The account never had it,
    /// so its absence from a pull is not the account removing it.
    private static func baseEntryIsCarried(_ key: String, base: AnyCodableValue?, carried: [String: AnyCodableValue]) -> Bool {
        guard let carriedValue = carried[key], let base else { return false }
        return settingValuesEqual(carriedValue, base, forKey: key)
    }

    /// Whether a server `null` for `key` is no value this build applies (`applyServerValues` ignores it and keeps the local
    /// value): every key but those of `omittedUntilPicked`, which a `null` un-picks. For a carried key such a `null` is not the
    /// account holding a value: the value kept here is still the other account's, never sent unless the listener changes it.
    private static func nullIsNoValue(forWireKey key: String) -> Bool {
        !omittedUntilPicked.contains { $0.wireKey == key }
    }

    /// Storage key for whether `proFirstSyncCompleted_<profileName>` was set before this build's first claim.
    private static func proFirstSyncGuardBeforeThisBuildKey(profileName: String) -> String {
        "proFirstSyncGuardBeforeThisBuild_\(profileName)"
    }

    /// Whether this device carried the legacy first-sync guard before this build's settings sync could
    /// set it: a 26.8 Pro device, or a Sync-tier device on any shipped build, neither of which kept a per-podcast record.
    /// Decided once, from the flag as it stands, no later than the first `claimProfileBase`; `applyFromProfile` claims before it
    /// can mark the flag, so a fresh install of this build, whichever settings step runs first, decides false. The account's
    /// per-podcast settings then keep the shipped first sync (`PodcastManager.claimPodcastSettingsBase`). Another account's
    /// guard is not this account's: dropping it decides false.
    func firstSyncGuardPredatesThisBuild(profileName: String) -> Bool {
        let key = Self.proFirstSyncGuardBeforeThisBuildKey(profileName: profileName)
        if defaults.object(forKey: key) == nil {
            defaults.set(proFirstSyncCompleted(profileName: profileName), forKey: key)
        }
        return defaults.bool(forKey: key)
    }

    /// Make the merge base (`proSettingsBase_<profileName>`) and the first-sync flag describe the active account, as
    /// `claimTierMemory(for:)` does for the tier memory and `PlayerManager.claimQueueSyncState` for the queue version.
    ///
    /// Every account on a device shares the default profile name, so a base another account's server confirmed would read that
    /// account's keys as this account's, and a key this account's server lacks as one it removed (the five
    /// `sleepTimerAuto*` keys would then reset to their defaults). Another account's base and flag are dropped, so this account's
    /// first reconcile is a first reconcile. A base with no owner (written before this build) is adopted by the active account,
    /// so an existing listener keeps it across the update. With no YourPods profile active, nothing is scoped. The account is
    /// the Firebase UID (`activeSyncAccount`); `applyFromProfile` never reaches here while it cannot be read.
    ///
    /// Dropping another account's base is where an account switch is detected, once per switch. The device then goes back to the
    /// built-in `syncConflictStrategy`: the strategy is the one key it does not
    /// carry. A plain local write, before this account is read: it seeds nothing (the base was just dropped, and the default is
    /// no customization), so the account's stored value still wins at its first successful read, and with none the one-time strategy push stores
    /// what the device then holds, `ask` or a strategy picked on this account since. Answers whether a switch was detected.
    @discardableResult
    private func claimProfileBase(profileName: String) -> Bool {
        // Before anything this build does can set the first-sync flag, the background path included.
        _ = firstSyncGuardPredatesThisBuild(profileName: profileName)
        guard let account = activeSyncAccount.key else { return false }
        let ownerKey = Self.proSettingsBaseAccountKey(profileName: profileName)
        let owner = defaults.string(forKey: ownerKey)
        guard owner != account else { return false }
        if owner != nil {
            Self.logger.info("Profile sync: another account's settings were synced here; syncConflictStrategy goes back to the default")
            syncConflictStrategy = Self.defaultSyncConflictStrategy
            Self.logger.info("Profile sync: the merge base for '\(profileName)' belonged to another account; this account's first reconcile starts fresh")
            defaults.removeObject(forKey: "proSettingsBase_\(profileName)")
            defaults.removeObject(forKey: Self.proSettingsCarriedKey(profileName: profileName))
            defaults.removeObject(forKey: "proFirstSyncCompleted_\(profileName)")
            defaults.set(true, forKey: Self.proFirstReconcileOwedAfterSwitchKey(profileName: profileName))
            defaults.set(false, forKey: Self.proFirstSyncGuardBeforeThisBuildKey(profileName: profileName))
            // For the per-podcast step, which the background path never runs: until its next claim it
            // must see this as a switch, even when its own record never had an owner.
            defaults.set(true, forKey: Self.podcastSettingsAccountChangedKey(profileName: profileName))
        }
        defaults.set(account, forKey: ownerKey)
        return owner != nil
    }

    /// Claims the settings base of `profileName` for the active account at the start of a Pro sync, before any step reads
    /// `syncConflictStrategy` (`claimProfileBase`). Answers whether an account switch was detected, which has put the device back
    /// on the default strategy. Nothing is claimed while the account's Firebase UID cannot be read.
    func claimSettingsBaseAtSyncStart(profileName: String) -> Bool {
        guard activeSyncAccount != .unavailable else { return false }
        return claimProfileBase(profileName: profileName)
    }

    /// Reconcile local global settings against the server's merged profile payload.
    ///
    /// Replaces the legacy "apply once on first sync, then local wins forever"
    /// model with an ongoing **three-way merge** (base snapshot / local / remote):
    ///
    /// - A key the user did **not** change locally adopts the server value
    ///   (web→iOS settings propagation — the behaviour the first-sync guard blocked).
    /// - A key the user **did** change locally is preserved and returned in the
    ///   sparse push payload (iOS→web). The server merges JSONB per key
    ///   (`payload || EXCLUDED.payload`), so a *full-blob* PATCH would clobber
    ///   another device's keys — therefore we push **only changed keys**.
    /// - A genuine same-key conflict (both changed since base) is resolved by
    ///   `syncConflictStrategy`: server-canonical for `.serverWins`/`.ask`,
    ///   local for `.deviceWins`. Settings conflicts never raise a UI prompt.
    ///
    /// The server stores one `updated_at` per profile blob (no per-key timestamps),
    /// so true newest-decision-wins is impossible here; same-key conflicts use the
    /// strategy above (per-key event-time ordering is a later phase).
    ///
    /// - Parameters:
    ///   - settings: decoded `ProProfileSettings` from `GET /settings/profile`,
    ///     or `nil` when the pull was gated/failed (free tier / offline).
    ///   - profileName: the profile name (also the base-snapshot key).
    /// - Returns: the **sparse** payload of keys this device should `PATCH`
    ///   (only keys where the local value won the merge).
    @discardableResult
    func applyFromProfile(_ settings: ProProfileSettings?, profileName: String) -> [String: AnyCodableValue] {
        // With the account's Firebase UID unreadable, whose base this is cannot be told. Nothing is merged, seeded,
        // dropped or pushed, and it is no switch.
        guard activeSyncAccount != .unavailable else {
            Self.logger.notice("Profile sync: the account's Firebase UID cannot be read; '\(profileName)' is left as it is this sync")
            return [:]
        }
        let remote = settings?.resolvedPayload
        // Before the base is read: a base another account's server confirmed is never merged against.
        claimProfileBase(profileName: profileName)
        // Before `local` is read, and before the adopt below: with no base for this profile (the fresh adopt and the legacy
        // migration), a stored value cannot be told from one adopted elsewhere, so a key the server holds as another type is
        // un-picked here and no branch re-asserts it. With a base the merge decides: an unchanged value adopts the server's (which
        // un-picks it), and a change the listener made here since goes out.
        if loadProfileBaseSnapshot(forKey: "proSettingsBase_\(profileName)") == nil {
            unpickKeysTheServerHoldsAsAnotherType(remote)
        }
        // Before `local` is read: a key this device never picked is absent from it, and the merge below only visits the
        // keys `local` has, so the server's value is adopted here and every branch then sees the key converged.
        adoptServerValuesForUnpickedKeys(remote)
        // A held out-of-vocabulary value is never this device's edit. Read once, before any branch can add a hold: a
        // value held by this very pull has `remote[key] != nil`, so the branches that look at the server's keys already leave it alone.
        let held = heldWireKeys()
        let local = asProfilePayload()
        let baseKey = "proSettingsBase_\(profileName)"
        let base = loadProfileBaseSnapshot(forKey: baseKey)

        // ── First reconcile for this profile ──────────────────────────────
        if base == nil {
            if proFirstSyncCompleted(profileName: profileName) {
                // Migration from the legacy local-wins-forever model: seed base = local
                // and re-assert local (local-wins) so the user's established prefs survive
                // the upgrade — but push only the keys that actually differ from the
                // server, honouring the sparse-PATCH rule. This branch never adopts a server
                // value over one this device holds; the pre-pass above adopted the server's
                // value for each key the device never picked, and those were not in `local` before it ran.
                Self.logger.info("Profile sync: migrated '\(profileName)' to reconcile model (base seeded from local)")
                // No server view: push only genuine customizations, never the full blob
                // (a full blob clobbers another device's keys). With a server view, push
                // only keys that differ from the server.
                var candidate: [String: AnyCodableValue]
                if let remote {
                    candidate = [:]
                    // Neither a held value nor a key whose server value is out of vocabulary is re-asserted. For one
                    // cycle the device behaves as its prior local value; the next steady-state merge adopts the server's word and holds it.
                    for (key, value) in local where !Self.settingValuesEqual(value, remote[key], forKey: key)
                        && !held.contains(key) && !Self.isOutOfVocabulary(remote[key], forWireKey: key) {
                        candidate[key] = value
                    }
                } else {
                    // A held value is not a customization.
                    candidate = customizedProfileKeys(in: local).filter { !held.contains($0.key) }
                }
                // Strip FIRST, save SECOND: the base must never record a key the
                // strip withheld from the wire. A key that IS going out is not yet
                // confirmed either — until `commitProfilePush` sees a 2xx, roll it
                // back too, or a lost PATCH reads clean forever (see `commitProfilePush`).
                let (push, withheld) = strippingUnsyncableLayoutKeys(candidate, base: base, remote: remote)
                let unconfirmed = withheld.union(push.keys)
                let rolledBack = Self.rollingBackWithheldKeys(local, withheld: unconfirmed, base: base)
                saveProfileBaseSnapshot(Self.followingTheServerForUnpickedKeys(rolledBack, local: local, remote: remote),
                                        forKey: baseKey)
                return push
            }
            guard let remote else {
                // Another account's base was dropped and this account's server has not been read yet. The
                // device's customizations are then mostly the other account's, and the PATCH has no version guard: push nothing,
                // seed nothing, and leave the first reconcile owed, so the next read that lands is a fresh adopt. A 402
                // (`proSettingsReadGated`: the account is Sync tier) is no read either ("a 402 is not a pull"),
                // so the switch survives it, and the account's first SUCCESSFUL read settles
                // every key both hold to the account's value. Nothing goes on the wire meanwhile: a gated PATCH is withheld anyway.
                if defaults.bool(forKey: Self.proFirstReconcileOwedAfterSwitchKey(profileName: profileName)) {
                    Self.logger.info("Profile sync: no server view for '\(profileName)' since the account changed (\(self.proSettingsReadGated ? "402" : "read failed")) — nothing pushed; the first reconcile waits for a successful read")
                    return [:]
                }
                // Fresh device, no server view (free tier / offline): seed base = local
                // and push only the user's actual customizations — NOT the full default
                // blob, which would clobber another free device's customized keys.
                // A held value is not a customization, and the profile this device holds it from is another one.
                let (push, withheld) = strippingUnsyncableLayoutKeys(customizedProfileKeys(in: local).filter { !held.contains($0.key) },
                                                                     base: base, remote: nil)
                let unconfirmed = withheld.union(push.keys)
                saveProfileBaseSnapshot(Self.rollingBackWithheldKeys(local, withheld: unconfirmed, base: base),
                                        forKey: baseKey)
                markProFirstSyncCompleted(profileName: profileName)
                return push
            }
            // Fresh device, server reachable: a three-way merge with an empty base.
            // What the device holds is a value set here, never a built-in default, and never a held word (that is
            // another profile's). A key both hold is a conflict settled by `syncConflictStrategy` through the one resolver
            // (`.serverWins`/`.ask` take the account's value, `.deviceWins` keeps the device's and pushes it), except a key
            // whose server value is out of vocabulary, which is held as the migration branch holds it, and a server `null`, which
            // un-picks the key as before (a stored null is no value). A key only the device holds is pushed; a default is never
            // pushed; every other key adopts the account's value.
            // After another account's base was dropped (`claimProfileBase`):
            // the strategy settles disagreement between this account's own devices, not leftovers from another account. What
            // the device carries from that account, its own `syncConflictStrategy` included, is not held for this one: the
            // account's value wins for every key both hold, under any strategy. Values carried from another
            // account are never pushed. A key only the device holds stays here, applied, and goes into this account's base at
            // its local value WITHOUT being sent (`proSettingsCarriedKey`), so it is not dirty: a change made on this account
            // goes out sparse as usual, and a later pull that still lacks it leaves it alone. The strategy is the one key the
            // device does not carry: it went back to the default when the switch was
            // detected (`claimProfileBase`), so here the account's own value wins, and with none the one-time strategy push stores
            // what the device holds now (`owedConflictStrategyPush`). The other account's choice is never sent.
            let afterAccountSwitch = defaults.bool(forKey: Self.proFirstReconcileOwedAfterSwitchKey(profileName: profileName))
            // Before the apply: the payload may carry this key itself.
            let strategy: SyncStrategy = afterAccountSwitch ? .serverWins : syncConflictStrategy
            let setHere = customizedProfileKeys(in: local).filter { !held.contains($0.key) }
            var kept: [String: AnyCodableValue] = [:]
            for (key, value) in setHere {
                guard let remoteValue = remote[key], remoteValue != .null,
                      !Self.isOutOfVocabulary(remoteValue, forWireKey: key) else { continue }
                let resolved = Self.resolveSettingKey(key: key, base: nil, local: value, remote: remoteValue,
                                                      hasRemote: true, strategy: strategy)
                if resolved.push != nil { kept[key] = value }
            }
            applyServerValues(remote.filter { kept[$0.key] == nil })
            // Base reflects what actually applied. An unparseable remote value of one of the five enum keys is held, and
            // `asProfilePayload()` records the raw word as the base; any other key whose remote value this build
            // could not parse keeps its local value in base (not the raw remote string).
            var newBase = asProfilePayload()
            for (key, value) in remote where newBase[key] == nil { newBase[key] = value }
            var seeded = kept
            var carried: [String: AnyCodableValue] = [:]
            for (key, value) in setHere where remote[key] == nil {
                if !afterAccountSwitch { seeded[key] = value } else if key != "syncConflictStrategy" { carried[key] = value }
            }
            // A key the account stores as a `null` this build does not apply keeps the device's value, which is the other
            // account's too: carried, as if the account lacked it.
            for (key, value) in setHere where afterAccountSwitch && remote[key] == .null && Self.nullIsNoValue(forWireKey: key)
                && key != "syncConflictStrategy" {
                carried[key] = value
            }
            let (push, withheld) = strippingUnsyncableLayoutKeys(seeded, base: base, remote: remote)
            let unconfirmed = withheld.union(push.keys)
            saveProfileBaseSnapshot(Self.rollingBackWithheldKeys(newBase, withheld: unconfirmed, base: base),
                                    forKey: baseKey)
            saveCarriedSettings(carried, profileName: profileName)
            if !carried.isEmpty {
                Self.logger.info("Profile sync: kept \(carried.count) key(s) carried from another account on this device for '\(profileName)', unsent")
            }
            markProFirstSyncCompleted(profileName: profileName)
            Self.logger.info("Profile sync: fresh adopt for '\(profileName)' — \(remote.count) server keys, seeded \(push.count)")
            return push
        }

        // ── Steady-state three-way merge ──────────────────────────────────
        guard let base else { return [:] }   // unreachable (handled above)
        let strategy = syncConflictStrategy   // capture once — stable for this cycle
        var merged = base
        var push: [String: AnyCodableValue] = [:]
        // Base entries carried from another account and never sent.
        var carried = loadCarriedSettings(profileName: profileName)

        for key in local.keys {
            // A held key reads as unchanged since base, so it is never dirty and follows the server. The apply
            // comparison below keeps the real `local[key]`, the held word, so a known server value still replaces the hold.
            let mergeLocal = held.contains(key) ? base[key] : local[key]
            // After a confirmed read, a removed sleep setting returns to its default. A new,
            // unsent local choice still seeds a key the server has never held. So does a base entry carried from another
            // account: this account never had it, so its absence is not a removal (an omitted key is left alone), and a change
            // made here since is pushed rather than lost to a removal the account never made.
            // A carried key the account stores as a `null` this build does not apply is read as one the account lacks: the
            // value kept here is not sent, and a change made here is, rather than lost to the `null` winning a conflict.
            let remoteValue: AnyCodableValue?
            if let remote, Self.autoSleepWireKeys.contains(key), base[key] != nil,
               !Self.baseEntryIsCarried(key, base: base[key], carried: carried) {
                remoteValue = remote[key] ?? .null
            } else if remote?[key] == .null, Self.nullIsNoValue(forWireKey: key),
                      Self.baseEntryIsCarried(key, base: base[key], carried: carried) {
                remoteValue = nil
            } else {
                remoteValue = remote?[key]
            }
            let (mergedValue, pushValue) = Self.resolveSettingKey(
                key: key,
                base: Self.effectiveBase(for: key, base: base[key], local: mergeLocal),
                local: mergeLocal,
                remote: remoteValue,
                hasRemote: remote != nil,
                strategy: strategy
            )
            if let mergedValue {
                // Apply locally only when we adopted a value different from current local.
                if !Self.settingValuesEqual(mergedValue, local[key], forKey: key) {
                    applyServerValues([key: mergedValue])
                    // Persist what ACTUALLY applied. An unknown value of one of the five enum keys is held, and
                    // `asProfilePayload()[key]` records the raw word as the base. Any other unparseable value
                    // leaves the local property unchanged, so base must reflect the local value (not the raw remote string).
                    // Otherwise the next sync sees false dirt and pushes the stale local value back, clobbering the newer remote value.
                    merged[key] = asProfilePayload()[key] ?? mergedValue
                } else {
                    merged[key] = mergedValue
                }
            }
            if let pushValue { push[key] = pushValue }
        }

        merged = Self.followingTheServerForUnpickedKeys(merged, local: local, remote: remote)

        // A carried key the account now holds (another of its devices set it) is the account's from here on, a stored `""`
        // included, and a `null` where it un-picks the key. A `null` this build does not apply holds no value (`nullIsNoValue`).
        if let remote {
            let holds: (String) -> Bool = { key in
                guard let value = remote[key] else { return false }
                return value != .null || !Self.nullIsNoValue(forWireKey: key)
            }
            if carried.keys.contains(where: holds) {
                carried = carried.filter { !holds($0.key) }
                saveCarriedSettings(carried, profileName: profileName)
            }
        }

        // Strip FIRST, save SECOND — see `rollingBackWithheldKeys`. Advancing the
        // base for a layout key the strip withheld makes it read as clean on
        // every later cycle, so it is never pushed again. A key that IS going
        // out over the wire gets the same rollback: the PATCH has not returned
        // 2xx yet, so recording it now would make a lost/failed push read clean
        // too — see `commitProfilePush`, which is the only thing allowed to
        // advance a pushed key's base entry.
        let (stripped, withheld) = strippingUnsyncableLayoutKeys(push, base: base, remote: remote)
        let unconfirmed = withheld.union(stripped.keys)
        saveProfileBaseSnapshot(Self.rollingBackWithheldKeys(merged, withheld: unconfirmed, base: base),
                                forKey: baseKey)
        return stripped
    }

    /// A wire key that is no local opinion until this device picks it or receives a value from the server: it is
    /// absent from `asProfilePayload()` until then, so no branch of `applyFromProfile` can push it, treat its absence as a change, or
    /// send a null. Each key is also its own `UserDefaults` key, and picked means `defaults.object(forKey:)` is not nil. One row per
    /// key; the case names the one wire type the key adopts. `applyServerValues` holds the key's apply rule and the getters its default.
    /// Not `private` so that a guard test can loop over `omittedUntilPicked` and prove each row is also in `applyServerValues`.
    enum OmittedUntilPicked: Sendable {
        case string(String, @Sendable (SettingsManager) -> String?)
        case bool(String, @Sendable (SettingsManager) -> Bool)
        case integer(String, ClosedRange<Int>, @Sendable (SettingsManager) -> Int)

        var wireKey: String {
            switch self {
            case .string(let key, _), .bool(let key, _), .integer(let key, _, _): key
            }
        }

        /// Whether the incoming value is valid for this key.
        func accepts(_ value: AnyCodableValue?) -> Bool {
            switch (self, value) {
            case (.string, .string?), (.bool, .bool?): true
            case (.integer(_, let range, _), _): SettingsManager.wireInteger(value, in: range) != nil
            default: false
            }
        }

        /// What a picked key sends: the stored value, unknown strings included.
        func payloadValue(of settings: SettingsManager) -> AnyCodableValue? {
            switch self {
            case .string(_, let raw): raw(settings).map { .string($0) }
            case .bool(_, let value): .bool(value(settings))
            case .integer(_, _, let value): .int(value(settings))
            }
        }
    }

    static let omittedUntilPicked: [OmittedUntilPicked] = [
        .string("ultraTranscriptSource", { $0.ultraTranscriptSourceRaw }),
        .string("ultraChaptersSource", { $0.ultraChaptersSourceRaw }),
        .bool("ultraInstantUnlock", { $0.ultraInstantUnlock }),
        .bool("ultraTopicJumpNote", { $0.ultraTopicJumpNote }),
        .bool("ultraTopicJumpSound", { $0.ultraTopicJumpSound }),
        .string("ultraTopicNext", { $0.ultraTopicNextRaw }),
        // Translation (R-01): "no write until the listener picks", so neither is a local opinion until set.
        .string("translateTargetLanguage", { $0.translateTargetLanguageRaw }),
        .bool("translateAuto", { $0.translateAuto }),
        // The allowance ring.
        .bool("ultraGauge", { $0.ultraGauge }),
        // The Ultra sponsors block's collapsed state: a device that never touched the toggle
        // must not push `false` over another device's choice.
        .bool("ultraSponsorsCollapsed", { $0.ultraSponsorsCollapsed }),
        // Finished Episodes in Playlists: a non-bool the server holds is never rewritten or nulled.
        .bool(playlistSkipFinishedWireKey, { $0.playlistSkipFinished }),
        .bool("sleepTimerAutoEnabled", { $0.sleepTimerAutoEnabled }),
        .integer("sleepTimerAutoStartMinute", sleepTimerAutoClockRange, { $0.sleepTimerAutoStartMinute }),
        .integer("sleepTimerAutoEndMinute", sleepTimerAutoClockRange, { $0.sleepTimerAutoEndMinute }),
        .integer("sleepTimerAutoMinutes", sleepTimerAutoDurationRange, { $0.sleepTimerAutoMinutes }),
        .string("sleepTimerAutoMode", { $0.sleepTimerAutoModeRaw }),
    ]

    // MARK: Out-of-vocabulary enum values

    /// The five global enum keys whose server value this build may not know. A value of one of them that this build's parser rejects is held verbatim, read as the default, never dirty (no sparse
    /// push carries it, as a change or as a null) and re-emitted unchanged by `asProfilePayload()`, the whole-state payload.
    /// Wire keys, not local ones: `autopilot` is `defaultAutoQueueMode` and `queueRemoval` is `queueRemovalAction` here.
    static let heldEnumWireKeys: [String] = ["glassAppearance", "syncConflictStrategy", "queueRemoval", "autopilot", "recentArtworkSize"]

    /// Where a held value lives: its own `UserDefaults` key, never the setting's. `autopilot` and `queueRemoval` store LOCAL vocabulary
    /// in their own keys (`normal`, `removeOnly`), so a held wire word that happens to spell a local word must never be read back as it.
    private static func heldServerValueKey(forWireKey key: String) -> String { "heldServerValue_\(key)" }

    /// Whether `value` is a string that the parser of `key`, one of `heldEnumWireKeys`, rejects. Anything else is false: a null, another
    /// type, an absent key, a key outside the five. Each arm is the parser `applyServerValues` uses, so the two cannot disagree.
    static func isOutOfVocabulary(_ value: AnyCodableValue?, forWireKey key: String) -> Bool {
        guard case .string(let raw)? = value else { return false }
        switch key {
        case "glassAppearance": return GlassAppearance(rawValue: raw) == nil
        // `""` is not a word here: the bridge reads it as unset, and so does `applyServerValues`.
        case "syncConflictStrategy": return !raw.isEmpty && SyncStrategy(rawValue: raw) == nil
        case "queueRemoval": return QueueRemovalAction.fromServerValue(raw) == nil
        case "autopilot": return AutoQueueMode.fromServerValue(raw) == nil
        case "recentArtworkSize": return RecentArtworkSize(rawValue: raw) == nil
        case "sleepTimerAutoMode": return AutoSleepMode(rawValue: raw) == nil
        default: return false
        }
    }

    /// The server's out-of-vocabulary word for `key`, held verbatim, or nil when none is held. Any setter of the key's property clears it.
    func heldServerValue(forWireKey key: String) -> String? {
        defaults.string(forKey: Self.heldServerValueKey(forWireKey: key))
    }

    /// Includes the sleep mode, whose raw value is stored in its own sparse setting.
    private func heldWireKeys() -> Set<String> {
        var keys = Set(Self.heldEnumWireKeys.filter { heldServerValue(forWireKey: $0) != nil })
        if let raw = sleepTimerAutoModeRaw, AutoSleepMode(rawValue: raw) == nil {
            keys.insert("sleepTimerAutoMode")
        }
        return keys
    }

    /// Holds `raw` for `key`: removes the property's own stored value, so the getter reads its default, and stores the word under the held
    /// key, both inside the property's `withMutation` so that a view bound to it refreshes. A key outside the five is ignored.
    private func holdServerValue(_ raw: String, forWireKey key: String) {
        let heldKey = Self.heldServerValueKey(forWireKey: key)
        func hold<Member>(_ keyPath: KeyPath<SettingsManager, Member>, ownKey: String) {
            withMutation(keyPath: keyPath) {
                defaults.removeObject(forKey: ownKey)
                defaults.set(raw, forKey: heldKey)
            }
        }
        switch key {
        case "glassAppearance": hold(\.glassAppearance, ownKey: "glassAppearance")
        case "syncConflictStrategy": hold(\.syncConflictStrategy, ownKey: "syncConflictStrategy")
        case "queueRemoval": hold(\.queueRemovalAction, ownKey: "queueRemovalAction")
        case "autopilot": hold(\.defaultAutoQueueMode, ownKey: "defaultAutoQueueMode")
        case "recentArtworkSize": hold(\.recentArtworkSize, ownKey: "recentArtworkSize")
        default: return
        }
        Self.logger.debug("Profile sync: the server's \(key) is a value this build does not know; holding it verbatim and reading the default")
    }

    // MARK: syncConflictStrategy left unset on the account

    /// Where this device records that the account behind `profileId` stores `syncConflictStrategy`. Keyed by
    /// the local profile, not the wire name: every account on a device can share `yourpodssync`. `PodcastManager.clearProfileData`
    /// removes it with the profile. Which account it was stored for is `conflictStrategyStoredAccountKey`.
    static func conflictStrategyStoredKey(profileId: String) -> String { "syncConflictStrategyStored_\(profileId)" }

    /// The account (`activeSyncAccount`) the marker of `conflictStrategyStoredKey` was written for. One local profile can be
    /// signed in to another account, and that account is owed its own one-time store.
    static func conflictStrategyStoredAccountKey(profileId: String) -> String { "syncConflictStrategyStoredAccount_\(profileId)" }

    /// Whether `account` stores `syncConflictStrategy` from this device (`recordConflictStrategyStored`): the marker is set, for
    /// this account. A marker from a build before the account was recorded (the first version was keyed by the local profile alone) is
    /// adopted by the account active at its first check, the one the profile is most likely still signed in to.
    private func conflictStrategyStored(profileId: String, account: String?) -> Bool {
        guard defaults.bool(forKey: Self.conflictStrategyStoredKey(profileId: profileId)) else { return false }
        let accountKey = Self.conflictStrategyStoredAccountKey(profileId: profileId)
        guard let storedFor = defaults.string(forKey: accountKey) else {
            if let account { defaults.set(account, forKey: accountKey) }
            return true
        }
        return storedFor == account
    }

    /// Whether `profileName` addresses the account's default settings profile, the only one the Nextcloud bridge reads.
    /// A renamed Sync Profile Name is a fork that the bridge never reads.
    private static func isDefaultSettingsProfile(_ profileName: String) -> Bool {
        YourPodsProClient.canonicalProfileName(profileName) == YourPodsProClient.canonicalProfileName("")
    }

    /// The one-time push that stores this device's `syncConflictStrategy` on an account that leaves it unset
    /// ("when in doubt, ask the user"). The Nextcloud bridge reads the default profile's key as
    /// `serverWins` unless it is a non-empty string, while this device shows and acts on `.ask`. The merge never pushes a value the
    /// server omits, so an account whose first reconcile had no server view, and whose listener never changed the setting, kept
    /// the key unset for good.
    ///
    /// Returns `["syncConflictStrategy": <this device's strategy>]` when all of these hold, otherwise nothing:
    /// - `settings` is this cycle's server view, and the caller PATCHes in this same cycle: `PATCH /settings/profile` has no
    ///   version guard, so a push from an older read could overwrite a choice made since;
    /// - the server's value is absent, a stored `null` or `""`. A known word is the account's choice, and any other string is
    ///   held, never overwritten;
    /// - this account (`account`, the active one's `activeSyncAccount` key) has not stored it from this device before
    ///   (`recordConflictStrategyStored`). The marker is per account: a profile signed in to another one stores it there once;
    /// - `profileName` is the default profile. A fork never reaches the bridge, so nothing is sent there;
    /// - no out-of-vocabulary word is held for the key: that word is not this device's to replace. A `""` held by an earlier
    ///   build is not a word.
    ///
    /// Every other key keeps `resolveSettingKey`'s rule that a value the server omits is never pushed.
    func owedConflictStrategyPush(_ settings: ProProfileSettings?, profileName: String, profileId: String,
                                  account: String?) -> [String: AnyCodableValue] {
        guard activeSyncAccount != .unavailable, !conflictStrategyStored(profileId: profileId, account: account),
              let remote = settings?.resolvedPayload else { return [:] }
        switch remote["syncConflictStrategy"] {
        case nil, .null?, .string("")?: break
        default: return [:]
        }
        guard Self.isDefaultSettingsProfile(profileName) else {
            Self.logger.debug("Profile sync: syncConflictStrategy is unset on the fork '\(profileName)', which the bridge never reads; not stored")
            return [:]
        }
        // A `""` held by a build before this push existed is no word (`isOutOfVocabulary`), and nothing applies `""` any more, so that hold would
        // never clear: it does not block. The pulled `ask` replaces it on the next cycle.
        guard (heldServerValue(forWireKey: "syncConflictStrategy") ?? "").isEmpty else {
            Self.logger.debug("Profile sync: syncConflictStrategy is unset on the server, but a held word is not this device's to replace; not stored")
            return [:]
        }
        // After an account switch the strategy is never carried: the account's first
        // successful read has put this device back on the default, so what goes out here is `ask`, never the other account's.
        Self.logger.info("Profile sync: the account leaves syncConflictStrategy unset; storing this device's \(self.syncConflictStrategy.rawValue) once")
        return ["syncConflictStrategy": .string(syncConflictStrategy.rawValue)]
    }

    /// Records that the account behind `profileId` stores `syncConflictStrategy`, once a PATCH that carried the key to the default
    /// settings profile has returned 2xx. Call it beside `commitProfilePush`, with the same captured payload.
    /// Any such PATCH counts, not only the one-time push: the fresh-adopt seed and a listener's change store the key too. A
    /// fork's PATCH records nothing. `account` is the account the PATCH was sent to (`owedConflictStrategyPush`).
    func recordConflictStrategyStored(_ confirmed: [String: AnyCodableValue], profileName: String, profileId: String,
                                      account: String?) {
        guard confirmed["syncConflictStrategy"] != nil, Self.isDefaultSettingsProfile(profileName) else { return }
        defaults.set(true, forKey: Self.conflictStrategyStoredKey(profileId: profileId))
        let accountKey = Self.conflictStrategyStoredAccountKey(profileId: profileId)
        if let account { defaults.set(account, forKey: accountKey) } else { defaults.removeObject(forKey: accountKey) }
    }

    /// The keys of `omittedUntilPicked` that a server value of another type (a null included) un-picks in every branch of
    /// `applyFromProfile`. Without this, the legacy-migration branch would re-assert a stored `playlistSkipFinished`,
    /// possibly adopted from another profile's server, over the server's non-bool, which the server holds verbatim and reads as
    /// Play Again. Applied before the merge where the profile has no base; with a base, the steady-state merge already un-picks an
    /// unchanged value and pushes only a change made here since. The other rows keep their branch rules.
    static let unpickedByAnotherTypeInEveryBranch = autoSleepWireKeys.union([playlistSkipFinishedWireKey])

    /// Un-picks each key of `unpickedByAnotherTypeInEveryBranch` that this device holds and the server holds as another type:
    /// the stored value is removed, the key reads its default and leaves `asProfilePayload()`, so nothing pushes it.
    private func unpickKeysTheServerHoldsAsAnotherType(_ remote: [String: AnyCodableValue]?) {
        guard let remote else { return }
        for row in Self.omittedUntilPicked where Self.unpickedByAnotherTypeInEveryBranch.contains(row.wireKey) {
            guard defaults.object(forKey: row.wireKey) != nil, let value = remote[row.wireKey], !row.accepts(value) else { continue }
            Self.logger.debug("Profile sync: the server holds \(row.wireKey) as another type; un-picked here, in every branch")
            applyServerValues([row.wireKey: value])
        }
    }

    /// Adopts the server's value for every key of `omittedUntilPicked` this device never picked, in every branch of
    /// `applyFromProfile`. The merge only visits the keys `local` has, so without this an omitted key is never adopted. Only a value
    /// of the key's own type is adopted, and stored raw (an unknown word included); a null, another type or an absent key leaves the
    /// key unpicked and omitting. A picked key is never touched here: that is the merge's to decide. The legacy-migration branch's
    /// "never adopt over a held value" is unaffected, because an unpicked key holds none.
    private func adoptServerValuesForUnpickedKeys(_ remote: [String: AnyCodableValue]?) {
        guard let remote else { return }
        for row in Self.omittedUntilPicked where defaults.object(forKey: row.wireKey) == nil {
            guard let value = remote[row.wireKey], row.accepts(value) else { continue }
            Self.logger.debug("Profile sync: adopted the server's \(row.wireKey) for a device that never picked one")
            applyServerValues([row.wireKey: value])
        }
    }

    /// Advance the base for the keys the server actually accepted.
    ///
    /// `applyFromProfile` deliberately leaves the pushed keys out of the base it saves: until
    /// the PATCH returns 2xx the server has NOT been told, and a base that records an unsent
    /// value makes the key read clean forever, so it is never retried and the next pull
    /// overwrites it. Call this — and only this — after a successful `patchProfileSettings`.
    ///
    /// Commits the payload that was CAPTURED and sent, never a re-read of current local state:
    /// a value edited while the request was in flight must stay dirty and go out next cycle.
    func commitProfilePush(_ payload: [String: AnyCodableValue], profileName: String) {
        guard !payload.isEmpty else { return }
        let baseKey = "proSettingsBase_\(profileName)"
        var base = loadProfileBaseSnapshot(forKey: baseKey) ?? [:]
        for (key, value) in payload { base[key] = value }
        saveProfileBaseSnapshot(base, forKey: baseKey)
        // A key the account has accepted is no longer carried from another account.
        let carried = loadCarriedSettings(profileName: profileName)
        if carried.keys.contains(where: { payload[$0] != nil }) {
            saveCarriedSettings(carried.filter { payload[$0.key] == nil }, profileName: profileName)
        }
    }

    /// The base to resolve a wire key against in the steady-state merge —
    /// `base`, unless a missing entry for a layout key is a false positive.
    ///
    /// `rollingBackWithheldKeys` removes rather than defaults a withheld key's
    /// base entry, on purpose: that is what keeps a genuine customization
    /// reading as dirty until it actually ships (the free→Pro case). But
    /// `resolveSettingKey` reads any `nil` base as "local changed", and a
    /// layout key is also withheld for an unrelated reason — it was never on
    /// the wire and still equals this platform's seed. For that second reason
    /// a missing base does not mean "customized, unsent"; it means "never
    /// touched at all". Left uncorrected, an untouched seed looked like a
    /// deliberate edit and, under `.deviceWins`, won a conflict against a
    /// layout another device had actually arranged and synced.
    ///
    /// Fires only when ALL of: `key` is a layout wire key, `base` is `nil`,
    /// and `local` is still exactly this platform's seed for that key. When it
    /// fires, it stands in the seed itself, so `resolveSettingKey` reads the
    /// key as clean, exactly as it would if the key had never been stripped
    /// from `base`. A key that was genuinely customized and synced already
    /// has a `base` entry (rolled back only while still unsent), so this can
    /// never mask a deliberate reset-to-seed — it only ever fires for a key
    /// that was never on the wire in the first place.
    ///
    /// `quickActionButtons` gets NO rule of its own here: inbound it
    /// resolves exactly like the sibling layout keys, strategy and all ("Respect
    /// `syncConflictStrategy` in all code paths"). A row arranged while the key was
    /// device-local is not the seed, so it has no base stand-in and meets a server row as
    /// a genuine conflict. Its only difference is outbound — see
    /// `quickActionButtonsDeliberatelyEdited` and `strippingUnsyncableLayoutKeys`.
    ///
    /// **Bool keys get the same rule against their factory default**.
    /// A key added in a later build is missing from every base recorded before it, so a
    /// device that upgrades reads its untouched default as a local edit: it pushed
    /// `voiceBoost: false` to a server that had nothing, and under `.deviceWins` it won a
    /// conflict against another device's deliberate `true`. A Bool key with no base entry
    /// that still equals `factoryDefaultProfilePayload` is untouched — it adopts the
    /// server and is not pushed until the user changes it. Every Bool key that is always in
    /// `asProfilePayload` is covered, so the next one added inherits this. (A key of `omittedUntilPicked` is not: it is absent
    /// while unpicked.)
    ///
    /// Scoped to Bool and String on purpose (String joined in 26.10.1, below). The same missing-base state also arises when a
    /// fresh-adopt seed push goes unconfirmed (`rollingBackWithheldKeys`), and for other
    /// types that retry is pinned (`playbackSpeed` in
    /// `test_everyApplyFromProfileBranch_leavesAPushedKeyUnconfirmedUntilCommitted`). For
    /// a Bool or String at its default, not re-seeding it is the point: a default carries no choice.
    /// Known limit: a Bool turned on and back off before the first sync after an upgrade
    /// is indistinguishable from untouched, and adopts the server.
    ///
    /// **String keys get the same rule** (26.10.1). The three Ultra keys are new to
    /// every base recorded before 26.10.1; without the rule an upgrading device reads its untouched
    /// `"ultra"` as a local edit, pushes it, and under `.deviceWins` overwrites a `"publisher"` the user
    /// chose on web. A String key with no base entry whose local value still equals
    /// `factoryDefaultProfilePayload[key]` is untouched. (None of the Ultra keys needs it any more: while unpicked each is absent from
    /// the payload altogether and so from `factoryDefaultProfilePayload`; a picked one is a real choice, even of the
    /// default. See `OmittedUntilPicked`.) The rule is generic: `autopilot`,
    /// `glassAppearance`, `syncConflictStrategy`, `queueRemoval`, `startPage` and `recentArtworkSize`
    /// follow it too. The same known limit applies: a value changed and changed back before the first
    /// sync after the upgrade adopts the server.
    private static func effectiveBase(for key: String,
                                      base: AnyCodableValue?,
                                      local: AnyCodableValue?) -> AnyCodableValue? {
        guard base == nil else { return base }
        if layoutWireKeys.contains(key), let seed = layoutSeeds[key] {
            return settingValuesEqual(local, layoutValue(seed), forKey: key) ? local : base
        }
        if case .bool? = local, case .bool? = factoryDefaultProfilePayload[key],
           local == factoryDefaultProfilePayload[key] {
            return local
        }
        // Same rule for String keys (26.10.1). Layout keys never reach here: their own
        // arm above returns first.
        if case .string? = local, case .string? = factoryDefaultProfilePayload[key],
           local == factoryDefaultProfilePayload[key] {
            return local
        }
        return base
    }

    /// Pure three-way resolution for a single global setting key.
    ///
    /// - Returns: `merged` — the value to store as the new base / apply locally;
    ///   `push` — non-nil when this device should `PATCH` the key.
    ///
    /// `key` selects the comparison: the two layout keys are compared as parsed
    /// documents, everything else byte-for-byte. Without it every dirty check
    /// below compares two serializations of one layout as bytes, which reads as
    /// a permanent local edit.
    static func resolveSettingKey(
        key: String,
        base: AnyCodableValue?,
        local: AnyCodableValue?,
        remote: AnyCodableValue?,
        hasRemote: Bool,
        strategy: SyncStrategy
    ) -> (merged: AnyCodableValue?, push: AnyCodableValue?) {
        let localChanged = !settingValuesEqual(local, base, forKey: key)

        guard hasRemote else {
            // No server view this cycle: keep local; push if dirty.
            return (local, localChanged ? local : nil)
        }

        if !localChanged {
            // User didn't touch the key → server is canonical.
            if let remote { return (remote, nil) }
            return (local, nil)   // server omitted the key; keep local, don't push
        }

        // Local changed since base.
        let remoteChanged = remote != nil && !settingValuesEqual(remote, base, forKey: key)
        if !remoteChanged {
            return (local, local)            // server unchanged → local wins, push it
        }
        if settingValuesEqual(remote, local, forKey: key) {
            return (local, nil)              // already converged
        }
        // Genuine conflict: both changed since base, to different values.
        switch strategy {
        case .deviceWins:
            return (local, local)
        case .serverWins, .ask:
            return (remote, nil)             // server-canonical (locked decision)
        }
    }

    /// Numeric-aware equality for setting values: `.int(2)` == `.double(2.0)`,
    /// and `nil`/`.null` are treated as equal (absent vs explicit null).
    static func settingValuesEqual(_ a: AnyCodableValue?, _ b: AnyCodableValue?) -> Bool {
        switch (a, b) {
        case (nil, nil),
             (.some(.null), nil), (nil, .some(.null)), (.some(.null), .some(.null)):
            return true
        case let (.some(x), .some(y)):
            if x == y { return true }
            if let dx = x.asDouble, let dy = y.asDouble { return dx == dy }
            return false
        default:
            return false
        }
    }

    /// Equality for a setting value, parsing the two layout keys before it
    /// compares them.
    ///
    /// Comparing two serializations of one document as bytes makes the key dirty
    /// forever. Web serializes independently, so its key order, spacing and
    /// number formatting differ from ours while describing an identical layout.
    /// Under `.ask`/`.serverWins` that is a PATCH every sync cycle; under
    /// `.deviceWins` it is an unbounded push loop. Neither shows anything on
    /// screen.
    ///
    /// Deliberately narrow: only the two registered document keys are parsed.
    /// A free-text setting may legitimately begin with `[`, and sniffing every
    /// string would let something like a vault name be reinterpreted as a
    /// layout.
    ///
    /// An unparseable value falls back to byte equality rather than reading as
    /// equal-to-everything, which would make the key permanently clean and
    /// silently stop syncing it.
    static func settingValuesEqual(_ a: AnyCodableValue?, _ b: AnyCodableValue?, forKey key: String) -> Bool {
        guard layoutWireKeys.contains(key),
              let left = layout(from: a), let right = layout(from: b) else {
            return settingValuesEqual(a, b)
        }
        return left == right
    }

    /// Apply a (possibly sparse) server payload to the corresponding local settings.
    /// Numeric keys tolerate either `.int` or `.double` server representations.
    private func applyServerValues(_ p: [String: AnyCodableValue]) {
        if let v = p["playbackSpeed"]?.asDouble { playbackSpeed = v }
        if let v = p["skipForwardSec"]?.asInt { skipForwardSeconds = v }
        if let v = p["skipBackwardSec"]?.asInt { skipBackwardSeconds = v }
        if let v = p["skipIntroSec"]?.asInt { skipIntroSeconds = v }
        if let v = p["skipOutroSec"]?.asInt { skipOutroSeconds = v }
        if let v = p["completionRemainingSec"]?.asInt { completionRemainingSeconds = v }
        if case .bool(let v)? = p["autoDownload"] { defaultAutoDownload = v }
        if case .bool(let v)? = p["archiveOnComplete"] { defaultArchiveOnComplete = v }
        if case .bool(let v)? = p["p3Enabled"] { p3Enabled = v }
        if case .bool(let v)? = p["trimSilence"] { trimSilenceEnabled = v }
        if case .bool(let v)? = p["volumeBoost"] { volumeBoostEnabled = v }
        if case .bool(let v)? = p["voiceBoost"] { voiceBoostEnabled = v }
        if case .bool(let v)? = p["normalizeLoudness"] { normalizeLoudnessEnabled = v }
        if case .bool(let v)? = p["newEpisodeNotificationsEnabled"] { newEpisodeNotificationsEnabled = v }
        if case .bool(let v)? = p["appBadgeEnabled"] { appBadgeEnabled = v }
        // The five enum keys (`heldEnumWireKeys`): a string this build parses goes through the setter; any other string is held verbatim
        // and never applied. A null or another type is ignored, as before.
        if case .string(let raw)? = p["autopilot"] {
            if let mode = AutoQueueMode.fromServerValue(raw) { defaultAutoQueueMode = mode } else { holdServerValue(raw, forWireKey: "autopilot") }
        }
        if case .string(let raw)? = p["glassAppearance"] {
            if let mode = GlassAppearance(rawValue: raw) { glassAppearance = mode } else { holdServerValue(raw, forWireKey: "glassAppearance") }
        }
        // A stored `""` is what the Nextcloud bridge reads as unset, not an out-of-vocabulary word: it is ignored
        // like a null, so the listener's pick stays and `owedConflictStrategyPush` stores it over the `""`.
        if case .string(let raw)? = p["syncConflictStrategy"], !raw.isEmpty {
            if let strategy = SyncStrategy(rawValue: raw) {
                syncConflictStrategy = strategy
            } else {
                holdServerValue(raw, forWireKey: "syncConflictStrategy")
            }
        }
        // Global prefs ported to sync. Translate web wire vocab → iOS local vocab.
        if case .string(let raw)? = p["queueRemoval"] {
            if let action = QueueRemovalAction.fromServerValue(raw) {
                queueRemovalAction = action
            } else {
                holdServerValue(raw, forWireKey: "queueRemoval")
            }
        }
        if case .bool(let v)? = p["autoHideOldEpisodes"] { autoHideOldEpisodes = v }
        if let v = p["autoHideKeepRecentCount"]?.asInt { autoHideKeepRecentCount = v }
        if case .string(let raw)? = p["startPage"] { defaultStartPage = Self.startPageLocalValue(raw) }
        if let v = p["syncIntervalSec"]?.asInt { syncInterval = v }
        // Compare clamped: an out-of-range remote value is adopted once, clamped, and is the same remote value on every
        // later sync. Re-assigning it each time would write defaults and re-render the Home grid for nothing.
        if let v = p["recentRows"]?.asInt, RecentGridLayout.clampRows(v) != recentRows { recentRows = v }
        if case .string(let raw)? = p["recentArtworkSize"] {
            if let size = RecentArtworkSize(rawValue: raw) { recentArtworkSize = size } else { holdServerValue(raw, forWireKey: "recentArtworkSize") }
        }
        // The keys of `omittedUntilPicked` (YourPods Ultra, Topics, Translation, Finished Episodes in Playlists).
        // A String key takes any string, stored exactly as received, an unknown word or a region tag included: every reader falls
        // back to the default for a word it does not know, and the stored word is re-emitted unchanged, never rewritten. A Bool key
        // takes a Bool. A null (a stored JSON null on the server) or a value of ANOTHER TYPE un-picks the key: the
        // stored value is removed, so it reads its default and leaves `asProfilePayload()`, exactly as the web reads that row. It is
        // not "no change": keeping the previous local value would disagree with the web on the same row. Nothing is written back to
        // the server: an un-picked key is never pushed, not even as a null, and the merge saves the server's value as the base
        // (`applyFromProfile`: in the steady-state merge, in the migration branch and in the fresh-adopt branch), so a pick made after
        // a sync that saw the server's current value differs from it and pushes, and a later valid server value is adopted. A pick
        // made in the same sync window as a change of the server's value is a both-sides-changed conflict, which
        // `syncConflictStrategy` decides.
        adoptStringOrUnpick(p["ultraTranscriptSource"], wireKey: "ultraTranscriptSource") { ultraTranscriptSourceRaw = $0 }
        adoptStringOrUnpick(p["ultraChaptersSource"], wireKey: "ultraChaptersSource") { ultraChaptersSourceRaw = $0 }
        adoptBoolOrUnpick(p["ultraInstantUnlock"], wireKey: "ultraInstantUnlock", keyPath: \.ultraInstantUnlock) { ultraInstantUnlock = $0 }
        adoptBoolOrUnpick(p["ultraTopicJumpNote"], wireKey: "ultraTopicJumpNote", keyPath: \.ultraTopicJumpNote) { ultraTopicJumpNote = $0 }
        adoptBoolOrUnpick(p["ultraTopicJumpSound"], wireKey: "ultraTopicJumpSound", keyPath: \.ultraTopicJumpSound) { ultraTopicJumpSound = $0 }
        adoptStringOrUnpick(p["ultraTopicNext"], wireKey: "ultraTopicNext") { ultraTopicNextRaw = $0 }
        adoptStringOrUnpick(p["translateTargetLanguage"], wireKey: "translateTargetLanguage") { translateTargetLanguageRaw = $0 }
        adoptBoolOrUnpick(p["translateAuto"], wireKey: "translateAuto", keyPath: \.translateAuto) { translateAuto = $0 }
        adoptBoolOrUnpick(p["ultraGauge"], wireKey: "ultraGauge", keyPath: \.ultraGauge) { ultraGauge = $0 }
        adoptBoolOrUnpick(p["ultraSponsorsCollapsed"], wireKey: "ultraSponsorsCollapsed", keyPath: \.ultraSponsorsCollapsed) { ultraSponsorsCollapsed = $0 }
        adoptBoolOrUnpick(p[Self.playlistSkipFinishedWireKey], wireKey: Self.playlistSkipFinishedWireKey,
                          keyPath: \.playlistSkipFinished) { playlistSkipFinished = $0 }
        adoptBoolOrUnpick(p["sleepTimerAutoEnabled"], wireKey: "sleepTimerAutoEnabled",
                          keyPath: \.sleepTimerAutoEnabled) { sleepTimerAutoEnabled = $0 }
        adoptIntegerOrUnpick(p["sleepTimerAutoStartMinute"], wireKey: "sleepTimerAutoStartMinute",
                             range: Self.sleepTimerAutoClockRange, keyPath: \.sleepTimerAutoStartMinute)
        adoptIntegerOrUnpick(p["sleepTimerAutoEndMinute"], wireKey: "sleepTimerAutoEndMinute",
                             range: Self.sleepTimerAutoClockRange, keyPath: \.sleepTimerAutoEndMinute)
        adoptIntegerOrUnpick(p["sleepTimerAutoMinutes"], wireKey: "sleepTimerAutoMinutes",
                             range: Self.sleepTimerAutoDurationRange, keyPath: \.sleepTimerAutoMinutes)
        adoptStringOrUnpick(p["sleepTimerAutoMode"], wireKey: "sleepTimerAutoMode") { sleepTimerAutoModeRaw = $0 }
        if let layout = Self.layout(from: p["homeSections"]) { homeSectionsLayout = layout }
        if let layout = Self.layout(from: p["navItems"]) { navItemsLayout = layout }
        if let layout = Self.layout(from: p["carPlayControls"]) { carPlayControlsLayout = layout }
        // Adopted, not edited — see `quickActionButtonsDeliberatelyEdited`.
        if let layout = Self.layout(from: p[Self.quickActionButtonsWireKey]) { adoptQuickActionsLayout(layout) }
    }

    /// A String key of `omittedUntilPicked`: a string is stored as received, a null or another type un-picks the key (it reads its
    /// default and leaves `asProfilePayload()`). An absent key is left alone. See the block in `applyServerValues`.
    private func adoptStringOrUnpick(_ value: AnyCodableValue?, wireKey: String, _ assign: (String?) -> Void) {
        guard let value else { return }
        if case .string(let raw) = value { assign(raw); return }
        if value != .null { Self.logger.debug("Profile sync: \(wireKey) held a value that is not a string; reading it as unset") }
        assign(nil)
    }

    /// A Bool key of `omittedUntilPicked`: a Bool is stored, a null or another type removes the stored value (the key reads its
    /// default and leaves `asProfilePayload()`). An absent key is left alone. See the block in `applyServerValues`.
    private func adoptBoolOrUnpick(_ value: AnyCodableValue?, wireKey: String, keyPath: KeyPath<SettingsManager, Bool>,
                                   _ assign: (Bool) -> Void) {
        guard let value else { return }
        if case .bool(let flag) = value { assign(flag); return }
        if value != .null { Self.logger.debug("Profile sync: \(wireKey) held a value that is not a boolean; reading it as its default") }
        withMutation(keyPath: keyPath) { defaults.removeObject(forKey: wireKey) }
    }

    private static func wireInteger(_ value: AnyCodableValue?, in range: ClosedRange<Int>) -> Int? {
        let integer: Int?
        switch value {
        case .int(let stored)?: integer = stored
        case .double(let stored)?: integer = Int(exactly: stored)
        default: integer = nil
        }
        return integer.flatMap { range.contains($0) ? $0 : nil }
    }

    private func adoptIntegerOrUnpick(_ value: AnyCodableValue?, wireKey: String, range: ClosedRange<Int>,
                                       keyPath: KeyPath<SettingsManager, Int>) {
        guard let value else { return }
        withMutation(keyPath: keyPath) {
            defaults.set(Self.wireInteger(value, in: range), forKey: wireKey)
        }
    }

    /// The factory-default global profile payload (every synced setting at its shipped
    /// default). Derived once from a fresh, isolated `SettingsManager` so it can never
    /// drift from the real defaults. Used to push only genuine customizations when there
    /// is no server view.
    private static let factoryDefaultProfilePayload: [String: AnyCodableValue] = {
        let suiteName = "com.yourpods.factory-default-probe"
        guard let probe = UserDefaults(suiteName: suiteName) else { return [:] }
        probe.removePersistentDomain(forName: suiteName)
        let payload = SettingsManager(defaults: probe).asProfilePayload()
        probe.removePersistentDomain(forName: suiteName)
        return payload
    }()

    /// Keys whose local value differs from the factory default — the user's genuine
    /// customizations. Pushing only these (instead of the full blob) keeps the
    /// sparse-PATCH guarantee when there is no server view to merge against.
    private func customizedProfileKeys(in local: [String: AnyCodableValue]) -> [String: AnyCodableValue] {
        let defaults = Self.factoryDefaultProfilePayload
        var out: [String: AnyCodableValue] = [:]
        for (key, value) in local where !Self.settingValuesEqual(value, defaults[key], forKey: key) {
            out[key] = value
        }
        return out
    }

    /// Load the last-reconciled server payload snapshot (the three-way merge base).
    private func loadProfileBaseSnapshot(forKey key: String) -> [String: AnyCodableValue]? {
        guard let data = defaults.data(forKey: key) else { return nil }
        return try? JSONDecoder().decode([String: AnyCodableValue].self, from: data)
    }

    /// Persist the reconciled payload as the new base snapshot.
    private func saveProfileBaseSnapshot(_ payload: [String: AnyCodableValue], forKey key: String) {
        guard let data = try? JSONEncoder().encode(payload) else { return }
        defaults.set(data, forKey: key)
    }

    /// Serialise the current settings as a profile payload for `PATCH /settings/profile`.
    ///
    /// Only includes settings that are meaningful to sync across devices.
    /// Device-specific settings (e.g. `watchSyncEnabled`) are intentionally excluded.
    ///
    /// A held out-of-vocabulary enum word (`heldEnumWireKeys`) is emitted verbatim, not the default its property reads.
    ///
    /// Every key is always present except the keys of `omittedUntilPicked` (`ultraTranscriptSource`, `ultraChaptersSource`,
    /// `ultraInstantUnlock`, `ultraTopicJumpNote`, `ultraTopicJumpSound`, `ultraTopicNext`, `translateTargetLanguage`,
    /// `translateAuto`, `ultraGauge`, `ultraSponsorsCollapsed` and `playlistSkipFinished`), which appear only once this device
    /// picks a value or receives one from the server. The server's global PATCH is a per-key overwrite, so a device
    /// that never chose must not send the default.
    func asProfilePayload() -> [String: AnyCodableValue] {
        var payload: [String: AnyCodableValue] = [
            "playbackSpeed":    .double(playbackSpeed),
            "skipForwardSec":   .int(skipForwardSeconds),
            "skipBackwardSec":  .int(skipBackwardSeconds),
            "skipIntroSec":     .int(skipIntroSeconds),
            "skipOutroSec":     .int(skipOutroSeconds),
            "completionRemainingSec": .int(completionRemainingSeconds),
            "autopilot":        .string(defaultAutoQueueMode.serverValue),
            "autoDownload":     .bool(defaultAutoDownload),
            "archiveOnComplete":.bool(defaultArchiveOnComplete),
            "p3Enabled":        .bool(p3Enabled),
            "trimSilence":      .bool(trimSilenceEnabled),
            "volumeBoost":      .bool(volumeBoostEnabled),
            // Plain Bool, like the pair above; web stores and echoes.
            "voiceBoost":       .bool(voiceBoostEnabled),
            "normalizeLoudness": .bool(normalizeLoudnessEnabled),
            "newEpisodeNotificationsEnabled": .bool(newEpisodeNotificationsEnabled),
            "appBadgeEnabled":  .bool(appBadgeEnabled),
            "glassAppearance":  .string(glassAppearance.rawValue),
            "syncConflictStrategy": .string(syncConflictStrategy.rawValue),
            // Global prefs ported to sync. Wire keys/vocab match web.
            "queueRemoval":     .string(queueRemovalAction.serverValue),
            "autoHideOldEpisodes": .bool(autoHideOldEpisodes),
            "autoHideKeepRecentCount": .int(autoHideKeepRecentCount),
            "startPage":        .string(Self.startPageWireValue(defaultStartPage)),
            "syncIntervalSec":  .int(syncInterval),
            // Recently Updated tuning. Shared with web, which mirrors both.
            "recentRows":       .int(recentRows),
            "recentArtworkSize": .string(recentArtworkSize.rawValue),
            // YourPods Ultra, Topics, Translation and playlists: the keys of `omittedUntilPicked` are added below,
            // only when picked or received.
            // Ordered layouts. Always present so the three-way merge can adopt a
            // remote value — the merge iterates `local.keys`, so a layout key omitted
            // here would never be adopted. (The keys of `omittedUntilPicked` are omitted
            // on purpose and adopted by `adoptServerValuesForUnpickedKeys` instead; no
            // layout key goes through that.) Omission from the PUSH happens later,
            // in `strippingUnsyncableLayoutKeys`.
            "homeSections":     Self.layoutValue(homeSectionsLayout),
            "navItems":         Self.layoutValue(navItemsLayout),
            "carPlayControls":  Self.layoutValue(carPlayControlsLayout),
            // Present always, like the others, so a remote row can be adopted. Whether it
            // is ever SENT is `quickActionButtonsDeliberatelyEdited`'s decision.
            Self.quickActionButtonsWireKey: Self.layoutValue(quickActionsLayout)
        ]
        // A key this device never picked is no local opinion, so it is absent: never pushed, never a null.
        // Added only when picked or received.
        for row in Self.omittedUntilPicked where defaults.object(forKey: row.wireKey) != nil {
            payload[row.wireKey] = row.payloadValue(of: self)
        }
        // A held out-of-vocabulary word is emitted verbatim in place of the default the property reads: this is the
        // whole-state payload, the one place that is allowed. `applyFromProfile` keeps it out of every sparse push.
        for key in Self.heldEnumWireKeys {
            if let held = heldServerValue(forWireKey: key) { payload[key] = .string(held) }
        }
        return payload
    }

    /// iOS `defaultStartPage` vocab (`home`/`library`/`upnext`) ↔ web `startPage` wire
    /// vocab (`home`/`library`/`upNext`). Only `upnext` differs in case.
    private static func startPageWireValue(_ local: String) -> String {
        local == "upnext" ? "upNext" : local
    }

    /// Inverse of `startPageWireValue` — web wire vocab → iOS local vocab.
    private static func startPageLocalValue(_ wire: String) -> String {
        wire == "upNext" ? "upnext" : wire
    }
}

// MARK: - Helpers

private extension Double {
    var nonZero: Double? { self == 0 ? nil : self }
}

/// How long a saved copy of a publisher's chapters or transcript is used before YourPods asks for a newer one: Settings › Advanced ›
/// Cache Duration (`SettingsManager.feedCacheDurationHours`). `ChapterService` and `TranscriptService` read it once per fetch.
enum FeedCacheLifetime {
    /// The setting's default: the 24 hours both services kept before the setting reached them.
    static let defaultHours = 24
    /// `defaultHours` in seconds: the services' lifetime until the app points them at Settings, and in a test that passes none.
    static let defaultSeconds = TimeInterval(defaultHours) * 3600
}
