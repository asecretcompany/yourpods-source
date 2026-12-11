import SwiftUI
import SwiftData
import Intents
import os
// ─── YourPods Pro ──────────────────────────────────────────────────────────
// Firebase is used EXCLUSIVELY for YourPods Pro account authentication.
// It is NOT required to build or run the app — Vault Mode (local-only)
// and gPodder sync work without it.
// See: https://opensource.yourpods.app
// ───────────────────────────────────────────────────────────────────────────
import FirebaseCore
import FirebaseAppCheck

@main
struct YourPodsApp: App {
    private static let logger = Logger(subsystem: "com.yourpods", category: "AppLifecycle")
    private static let getStartedLogger = Logger(subsystem: "com.yourpods", category: "getStarted")
    
    let modelContainer: ModelContainer
    private let launchPersistence: AppLaunchPersistencePolicy
    /// Whether launch attached the active profile's sync client. Decided once in `init`
    /// (`SyncLifecyclePolicy.attachesSyncProfileAtLaunch`) and read again by the startup
    /// `.task`, which skips the startup apply of persisted actions when it is false.
    private let attachesSyncProfile: Bool
    /// The Firebase auth-state listener's token (`FirebaseAuthProvider.observeAuthState`), kept for the app's lifetime. Nil in a Mac
    /// test host, which registers no listener.
    private let authStateObservation: (any NSObjectProtocol)?
    @State private var audioManager: AudioManager
    @State private var settingsManager: SettingsManager
    @State private var playerManager: PlayerManager
    @State private var podcastManager: PodcastManager
    @State private var navigationState: NavigationState
    @State private var sleepTimerManager: SleepTimerManager
    @State private var autoSleepCoordinator: AutoSleepCoordinator
    @State private var downloadManager: DownloadManager
    @State private var verifiedLocalAudioSources: VerifiedLocalAudioSnapshot
    @State private var networkMonitor: NetworkMonitor
    @State private var subscriptionManager: SubscriptionManager
    /// Held strongly here: `PodcastManager.syncAdmission` is weak.
    @State private var entitlementStore: EntitlementStore
    @State private var macFeatureGate: MacFeatureGate
    @State private var macUnlockPresenter: MacUnlockPresenter
    private let macUnlockPurchases: MacUnlockPurchaseService
    private let isMacUnlockTestHost: Bool
    @State private var chapterCoordinator: ChapterCoordinator
    @State private var ultraStore: UltraStore
    /// Who the Ultra account is, and the client Ultra may call on it.
    @State private var ultraAccounts: UltraAccountResolver
    /// Drains Ultra's done marks and ratings after a sync in Ultra-only mode. The sync entry point holds it
    /// weakly, so the app holds it: without a holder the pass would silently never run.
    @State private var ultraAfterSyncPass: UltraAfterSyncPass
    /// Follows waiting to end because their podcasts left this device's library in Ultra-only mode. The
    /// removal hook and the after-sync pass hold it weakly, so the app holds it.
    @State private var ultraUnfollowOutbox: UltraUnfollowOutbox
    /// The Ultra offer, its purchase and the wait for the server to confirm it.
    @State private var ultraOfferModel: UltraOfferModel
    @State private var ultraPurgeRecheck: UltraPurgeRecheck
    /// What's New and News for the Home card. Asked only on a return to the foreground, below.
    @State private var announcementStore: AnnouncementStore
    @State private var ultraRun: UltraRunPlayer
    @State private var transcriptPresentation: (any TranscriptPresentationProviding)?
    /// The saved-transcript store, publisher copies and optional on-device generator.
    @State private var macTranscriptComposition: MacTranscriptUIComposition
    @State private var episodeDragStore = EpisodeDragStore()
    /// The one importer every entry point uses.
    @State private var podcastImporter: PodcastImporter

    #if os(iOS)
    @State private var iosTranscriptTools = IOSTranscriptTools()

    /// Installs `AppDelegate` so iOS can hand the app its background-download
    /// completion handler when it relaunches us to deliver finished downloads.
    /// Without this there is no `UIApplicationDelegate` at all and
    /// `application(_:handleEventsForBackgroundURLSession:completionHandler:)` is
    /// never called — see `AppDelegate` for what that costs.
    @UIApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate
    #endif

    #if os(macOS)
    // The one macOS seam in this shared file: SwiftUI attaches an app delegate
    // only from the App struct. Every Mac behavior lives in YourPods/YourPods/Mac/.
    @NSApplicationDelegateAdaptor(MacAppDelegate.self) private var macAppDelegate
    private let macAgentFixture: MacAgentFixture?
    private let macAgentConnections: MacAgentConnections?
    private var isMacAgentBackgroundLaunch: Bool {
        macAgentFixture?.isBackgroundLaunch == true || macAgentConnections?.isBackgroundLaunch == true
    }
    @State private var macMenuBarLifecycle: MacMenuBarLifecycle
    @Environment(\.openWindow) private var openWindow

    private var macTranscriptTools: MacTranscriptToolsAdapter {
        MacTranscriptToolsAdapter(isMacUnlocked: { macFeatureGate.isMacUnlocked },
            requestMacUnlock: macUnlockPresenter.requestCallback(for: .mainWindow),
            openTranscriptSearch: { openWindow(id: "transcript-search") },
            openLiveCaptions: { openWindow(id: "live-captions") },
            macUnlockRevision: { macFeatureGate.macUnlockRevision })
    }

    private var macSearchTranscriptTools: MacTranscriptToolsAdapter {
        MacTranscriptToolsAdapter(isMacUnlocked: { macFeatureGate.isMacUnlocked },
            requestMacUnlock: macUnlockPresenter.requestCallback(for: .transcriptSearchWindow),
            openTranscriptSearch: { openWindow(id: "transcript-search") },
            openLiveCaptions: { openWindow(id: "live-captions") },
            macUnlockRevision: { macFeatureGate.macUnlockRevision })
    }

    private var macCaptionsTranscriptTools: MacTranscriptToolsAdapter {
        MacTranscriptToolsAdapter(isMacUnlocked: { macFeatureGate.isMacUnlocked },
            requestMacUnlock: macUnlockPresenter.requestCallback(for: .liveCaptionsWindow),
            openTranscriptSearch: { openWindow(id: "transcript-search") },
            openLiveCaptions: { openWindow(id: "live-captions") },
            macUnlockRevision: { macFeatureGate.macUnlockRevision })
    }
    #endif

    @Environment(\.scenePhase) private var scenePhase
    /// Whether the launch `/auth/session` check needs a retry on a later foreground (subs-4).
    @State private var launchSessionCheck = LaunchSessionCheckRetry()
    
    /// Changing this forces a complete tear-down and rebuild of the view tree.
    @State private var viewTreeId = UUID()
    
    /// True while the deferred startup save (applyEpisodeActions) is running.
    /// Shows a brief loading indicator so stale positions aren't visible.
    @State private var isApplyingStartupActions = false
    
    /// Tracks the in-flight foreground sync task so it can be cancelled on background.
    /// Prevents 0x8BADF00D watchdog kills when the system terminates the app
    /// while a heavy SwiftData save is blocking the main thread.
    #if os(iOS)
    @State private var foregroundSyncRun: LifecycleBackgroundRun?
    @State private var backgroundSaveRun: LifecycleBackgroundRun?
    #endif
    
    /// Key for storing the last-launched build number.
    private static let lastBuildKey = "lastLaunchedBuildNumber"
    
    /// Sentinel key: set before a heavy save, cleared after.
    /// If still set on next launch, the previous save crashed the process.
    private static let saveSentinelKey = "saveSentinelInProgress"

    /// Every model the store holds. `ModelAttributeNameGuardTests` checks each one's stored
    /// property names against Core Data's own accessors.
    nonisolated static var persistentModelTypes: [any PersistentModel.Type] {
        [Podcast.self, Episode.self, Annotation.self]
    }
    
    /// The current build number from the bundle.
    private static var currentBuild: String {
        Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "0"
    }
    
    // MARK: - Recovery Decision Helpers
    
    /// What recovery action to take after a preflight health verdict.
    enum RecoveryAction: Equatable {
        /// Store is healthy or diagnosis was inconclusive — do not delete.
        case none
        /// Store is definitively corrupted — delete and recreate.
        case deleteAndRecreate
    }
    
    /// Classification of a ModelContainer creation error.
    enum ContainerErrorClass: Equatable {
        /// Migration failure or definitive corruption — delete + retry is appropriate.
        case migrationOrCorruption
        /// Transient environment issue (disk full, permissions, data protection) — do NOT delete.
        case transientEnvironment
    }
    
    /// Determine the recovery action for a given health verdict.
    ///
    /// Delete ONLY when the store is definitively corrupted AND the device
    /// is in a state where file I/O is reliable (protected data available).
    ///
    /// - Parameters:
    ///   - verdict: The tri-state health verdict from `preflightVerdict`.
    ///   - protectedDataAvailable: Whether the store file is readable right now
    ///     (`StoreHealthProbe.storeIsReadable`) — `openStore` passes that.
    /// - Returns: The appropriate recovery action.
    static func recoveryAction(for verdict: StoreHealthVerdict, protectedDataAvailable: Bool) -> RecoveryAction {
        switch verdict {
        case .healthy, .indeterminate:
            return .none
        case .corrupt:
            // Only delete when we trust the diagnosis — data protection
            // lockout can cause false-positive corruption verdicts.
            return protectedDataAvailable ? .deleteAndRecreate : .none
        }
    }
    
    /// Classify a ModelContainer creation error to decide if deletion is appropriate.
    ///
    /// Walks the `NSUnderlyingErrorKey` chain looking for known error patterns.
    ///
    /// - Parameter error: The error from `ModelContainer(for:configurations:)`.
    /// - Returns: The error class.
    static func classifyContainerCreationError(_ error: Error) -> ContainerErrorClass {
        // Walk the underlying error chain looking for transient patterns
        var current: Error? = error
        while let err = current {
            let nsErr = err as NSError
            
            // Cocoa file-system errors that indicate transient conditions
            let transientCocoaCodes = [
                NSFileWriteOutOfSpaceError,      // Disk full
                NSFileWriteNoPermissionError,     // Permission denied
                NSFileWriteVolumeReadOnlyError,   // Read-only filesystem
            ]
            if nsErr.domain == NSCocoaErrorDomain && transientCocoaCodes.contains(nsErr.code) {
                return .transientEnvironment
            }
            
            // POSIX errors: ENOSPC (28), EACCES (13), EROFS (30), EIO (5)
            let transientPosixCodes = [28, 13, 30, 5]
            if nsErr.domain == NSPOSIXErrorDomain && transientPosixCodes.contains(nsErr.code) {
                return .transientEnvironment
            }
            
            // Walk deeper
            current = nsErr.userInfo[NSUnderlyingErrorKey] as? Error
        }
        
        // Default: migration or corruption — deletion + retry is appropriate
        return .migrationOrCorruption
    }

    /// Open the SwiftData store at launch, setting it aside only when that can help.
    ///
    /// Launch sets the store aside (see `setStoreAside`), and clears sync state with it, only when the
    /// store file is readable right now AND either the preflight proves
    /// corruption or SwiftData fails with a migration or corruption error.
    /// Everything else keeps the library: an unreadable store (data protection
    /// before the first unlock after a restart), an inconclusive preflight, or
    /// a transient container error such as a full disk. Deleting fixes none of
    /// those, and the next launch opens the store normally. A 26.9.0 test
    /// build hit this on a background launch, back when launch deleted on any
    /// failure and then crashed anyway.
    ///
    /// Every dependency is a closure so `StoreOpenRecoveryTests` can drive the
    /// decision without a real store, a locked device, or a `ModelContainer`.
    ///
    /// - Returns: The container, or the error launch should terminate with.
    ///   Each step sets the store aside at most once — a corrupt preflight, then a failed
    ///   first container attempt — and a failed retry is final.
    static func openStore<Container>(
        storeIsReadable: () -> Bool,
        preflightVerdict: () -> StoreHealthVerdict,
        makeContainer: () throws -> Container,
        deleteStore: () -> Void,
        clearSyncState: () -> Void
    ) -> Result<Container, Error> {
        let readable = storeIsReadable()

        if readable {
            let verdict = preflightVerdict()
            Self.logger.notice("⟦store-open⟧ preflight: \(String(describing: verdict), privacy: .public)")
            if recoveryAction(for: verdict, protectedDataAvailable: readable) == .deleteAndRecreate {
                Self.logger.warning("⟦store-open⟧ preflight found a corrupt store — deleting it before SwiftData init")
                deleteStore()
                clearSyncState()
            }
        } else {
            // Nothing a probe finds on an unreadable store can justify a delete,
            // and the probe itself writes (SHM delete, write probe, checkpoint).
            Self.logger.warning("⟦store-open⟧ store file is not readable — skipping the preflight; the store will not be deleted this launch")
        }

        let firstError: Error
        do {
            return .success(try makeContainer())
        } catch {
            firstError = error
        }

        let errorClass = classifyContainerCreationError(firstError)
        guard readable, errorClass == .migrationOrCorruption else {
            Self.logger.fault("⟦store-open⟧ ModelContainer failed; keeping the store (readable=\(readable), class=\(String(describing: errorClass), privacy: .public)): \(String(describing: firstError), privacy: .public)")
            return .failure(firstError)
        }

        Self.logger.warning("⟦store-open⟧ ModelContainer failed with a migration or corruption error — deleting the store and retrying: \(String(describing: firstError), privacy: .public)")
        deleteStore()
        clearSyncState()
        do {
            return .success(try makeContainer())
        } catch {
            Self.logger.fault("⟦store-open⟧ ModelContainer failed again after deleting the store: \(String(describing: error), privacy: .public)")
            return .failure(error)
        }
    }
    
    init() {
        let launchPersistence = AppLaunchPersistencePolicy(
            platform: .current, isTestHost: NSClassFromString("XCTestCase") != nil)
        self.launchPersistence = launchPersistence
        let launchDefaults: UserDefaults
        do {
            launchDefaults = try launchPersistence.makeDefaults()
        } catch {
            // Only native XCTest isolation can fail here. Refuse that host before any live path.
            Self.logger.fault("Mac test-host isolation unavailable; refusing unsafe startup: \(String(describing: error), privacy: .public)")
            exit(EXIT_FAILURE)
        }

        // Before anything can read `InstallIdentity.installId`.
        InstallIdentity.recordDeviceFacts()

        // ── Diagnostic: capture Objective-C exception messages ──
        // Runs on whichever thread raised the exception. `@Sendable` keeps it free of the main-actor
        // check it would otherwise inherit from this App's init; the body touches no main-actor state.
        launchPersistence.performLaunchWrites {
            NSSetUncaughtExceptionHandler { @Sendable exception in
                let message = """
                ⚠️ UNCAUGHT EXCEPTION: \(exception.name.rawValue)
                Reason: \(exception.reason ?? "unknown")
                User Info: \(exception.userInfo ?? [:])
                Stack: \(exception.callStackSymbols.joined(separator: "\n"))
                """
                Logger(subsystem: "com.yourpods", category: "crash").fault("\(message)")
                // Also write to a file for easy retrieval
                let crashLog = FileManager.default.temporaryDirectory.appendingPathComponent("yourpods_crash.log")
                try? message.write(to: crashLog, atomically: true, encoding: .utf8)
            }
        }
        
        launchPersistence.performLaunchWrites {
            // ── Stamp the current build number ──
            let lastBuild = UserDefaults.standard.string(forKey: Self.lastBuildKey) ?? ""
            if Self.currentBuild != lastBuild {
                UserDefaults.standard.set(Self.currentBuild, forKey: Self.lastBuildKey)
            }
        
            // ── Clear stale crash sentinel from previous app versions ──
            // Previous versions used a sentinel + ModelContext.save() as a write probe.
            // That probe could itself crash with pread() — the very thing it was
            // designed to detect. The preflight check now uses the raw sqlite3 C API
            // for write validation (returns error codes instead of crashing).
            // Clear any stale sentinel so users upgrading from an older version
            // don't get stuck in a "previous crash detected" state.
            if UserDefaults.standard.bool(forKey: Self.saveSentinelKey) {
                Self.logger.info("Clearing stale save sentinel from previous app version")
                UserDefaults.standard.set(false, forKey: Self.saveSentinelKey)
            }
        
        }

        let schema = Schema(Self.persistentModelTypes)
        var liveStoreURL: URL?
        let opened: Result<ModelContainer, Error> = launchPersistence.openContainer(inMemory: {
            Result {
                let config = ModelConfiguration(schema: schema, isStoredInMemoryOnly: true)
                return try ModelContainer(for: schema, configurations: [config])
            }
        }, durable: {
            let storeURL = Self.modelStoreURL()
            #if os(macOS)
            // The Mac app has a second group for agent IPC. Keep the library and its health probe on the original store.
            let config = ModelConfiguration(schema: schema, url: storeURL)
            #else
            let config = ModelConfiguration(schema: schema, isStoredInMemoryOnly: false)
            #endif
            liveStoreURL = storeURL

            // ── Open the store ──
            // `openStore` decides whether launch may delete the store.
            // Container creation runs Core Data's own WAL recovery and (after an
            // app update) lightweight migration — multi-transaction writes on a
            // connection we cannot pragma-protect. Wrap in a suspension assertion:
            // BGAppRefreshTask cold-launches run this in the background.
            // No UIApplication exists yet (App.init runs before UIApplicationMain), so this open
            // relies on SuspensionGuard's process-assertion fallback. AppDelegate installs the
            // application for later writes.
            return Self.openStore(
                storeIsReadable: { StoreHealthProbe.storeIsReadable(storeURL: storeURL) },
                preflightVerdict: { StoreHealthProbe.preflightVerdict(storeURL: storeURL) },
                makeContainer: {
                    try SuspensionGuard.shared.withProtection("containerInit") {
                        try ModelContainer(for: schema, configurations: [config])
                    }
                },
                deleteStore: { Self.setStoreAside(storeURL: Self.modelStoreURL()) },
                clearSyncState: { Self.clearSyncStateForStoreRecovery() }
            )
        })
        let container: ModelContainer
        switch opened {
        case .success(let openedContainer):
            container = openedContainer
        case .failure(let error):
            // `openStore` either kept the store (unreadable, inconclusive, or a
            // transient error) or deleted it once and still could not open one.
            // Either way there is no store this launch, and running sync or
            // playback against nothing is worse than stopping. The next launch
            // tries again; a store kept because it was unreadable opens once the
            // phone has been unlocked.
            fatalError("Could not open the SwiftData store: \(error)")
        }
        
        modelContainer = container

        let transcriptResolver = PlaybackEpisodeResolver(container: container)
        
        // ── Disable SwiftData autosave timer ──
        // SwiftData defaults to autosaveEnabled = true, installing an NSTimer that
        // periodically calls modelContext.save(). This races with our explicit saves
        // during sync (applyActionsForPodcast, updateEpisodeProgress, flushProgressToDisk)
        // and can crash in sqlite3ExprDeleteNN when the autosave fires while model objects
        // are mid-mutation. We manage all 20+ save points explicitly with throttling,
        // cooperative yielding, and critical flush points — the autosave timer is redundant.
        modelContainer.mainContext.autosaveEnabled = false
        
        let launchQueueStore = launchPersistence.queueSnapshotURL.map { QueueSnapshotStore(fileURL: $0, readOnly: true) }
        #if os(macOS)
        let macAgentFixture = MacAgentFixture.load(isTestHost: launchPersistence.isMacTestHost)
        self.macAgentFixture = macAgentFixture
        let authorizationFixture = MacAgentAuthorizationFixture.load(isTestHost: launchPersistence.isMacTestHost)
        let queueStore = authorizationFixture?.queueStore ?? macAgentFixture?.queueStore ?? launchQueueStore
        #else
        let queueStore = launchQueueStore
        #endif
        let audioDefaults: UserDefaults? = NSClassFromString("XCTestCase") != nil && !launchPersistence.isMacTestHost
            ? nil : launchDefaults
        let audio = AudioManager(queueDefaults: audioDefaults, queueSnapshotStore: queueStore,
                                 queuePersistenceReadOnly: launchPersistence.queuePersistenceReadOnly)
        if launchPersistence.allowsLaunchWriters, #available(iOS 27, macOS 27, *) {
            audio.nowPlayingRelevance = NowPlayingRelevanceLifecycle(sink: SystemNowPlayingRelevanceSink())
            audio.nowPlayingRelevance?.clear()
        }
        // The Pro sync state is owned by the account's Firebase UID, read locally at each sync.
        let settings = SettingsManager(defaults: launchDefaults, firebaseUID: { FirebaseAuthProvider().currentUserID })
        // Settings › Advanced › Cache Duration: how long a publisher's saved chapters and transcripts are used before they are
        // fetched again. Read once per fetch, never on a playback tick.
        let cacheLifetime: @Sendable () -> TimeInterval = { [settings] in TimeInterval(settings.feedCacheDurationHours) * 3600 }
        ChapterService.shared.setLifetime(cacheLifetime)
        TranscriptService.shared.setLifetime(cacheLifetime)
        let player = PlayerManager(audioManager: audio, migrationDefaults: launchDefaults,
                                   allowsLaunchMigrations: launchPersistence.allowsLaunchWriters)
        let podcast: PodcastManager
        if launchPersistence.isMacTestHost {
            podcast = PodcastManager(modelContext: modelContainer.mainContext,
                                     storeURLProvider: { nil }, storeHealthCheck: { true })
        } else {
            podcast = PodcastManager(modelContext: modelContainer.mainContext)
        }
        let importer = PodcastImporter(library: podcast, fetcher: RSSService(), resolver: AppleShowResolver(),
                                       announce: ImportAccessibility.post)

        // Resolve the saved start page before the root knows its container width.
        // An enabled start destination beyond the compact cap is retained by the first projection.
        // Ultra remains absent until the unpersisted session entitlement arrives.
        let visibleAtLaunch = RenderedTabs.initialDestinations(
            from: settings.navItemsLayout, context: NavLayout.RenderContext(ultra: false))
        let navState = NavigationState(startPage: settings.defaultStartPage, visible: visibleAtLaunch)
        navState.isOnboardingComplete = { settings.hasCompletedOnboarding }   // a screen link does nothing under onboarding
        
        player.podcastManager = podcast
        player.settingsManager = settings
        podcast.playerManager = player
        // "Get started" played latch: the engine's false→true edge only, never a tick. Both platforms.
        audio.onPlaybackStarted = { [weak settings] in settings?.recordPlaybackStarted() }
        
        let download = DownloadManager(downloadsDirectory: launchPersistence.downloadsDirectory)
        let sourceMetadata = download.sourceMetadataStore
        let checkedSources = VerifiedLocalAudioSnapshot(
            sourceRevision: { [weak download] in download?.settledSourceRevision ?? 0 },
            isSourceSettled: { [weak download] in download?.sourcesAreSettled == true },
            verify: { guid, url in try? await sourceMetadata.verifiedIdentity(guid: guid, fileURL: url) })
        _verifiedLocalAudioSources = State(initialValue: checkedSources)
        download.onSourceMutationWillBegin = { [weak checkedSources, weak audio] guid in
            checkedSources?.invalidate()
            audio?.invalidateLocalAudioAuthorization(forGuid: guid)
        }
        download.onSourceMutationDidSettle = { [weak download, weak checkedSources] in
            guard let download, download.sourcesAreSettled else { return }
            checkedSources?.scheduleRefresh(files: download.downloadedFiles)
        }
        audio.refreshLocalAudioSources = { [weak download, weak checkedSources] in
            guard let download, let checkedSources else { return }
            do {
                try await download.waitForSettledSources()
                await checkedSources.refresh(files: download.downloadedFiles)
            } catch { checkedSources.invalidate() }
        }
        podcast.downloadManager = download
        podcast.settingsManager = settings
        player.downloadManager = download

        // Re-attempt any protected-feed download that was still in flight when
        // the app was last terminated. Public-feed downloads already
        // survive termination via the background URLSession itself; protected
        // feeds fall back to a foreground session that does not, so
        // DownloadManager persists just enough (guid + feed URL, never the
        // credential) to look the Authorization header up again here.
        launchPersistence.performLaunchWrites { download.resumePendingProtectedDownloads() }

        // Wire queue items provider so episode action sync can look up metadata
        // for queue-only episodes (added without subscribing to the podcast).
        podcast.episodeActionSync.setQueueItemsProvider { [weak audio] in
            guard let audio else { return [] }
            var items = audio.queue
            if let current = audio.currentItem {
                items.insert(current, at: 0)
            }
            return items
        }
        
        // Re-attach local file URLs to restored queue items so downloaded
        // episodes play offline after a cold start. AudioManager defers this operation until
        // its owned queue bootstrap completes; download repair must also have settled.
        // The manager retains this app-owned action through suspension or an initialization retry.
        download.whenReady { [weak audio, weak checkedSources] ready in
            guard let audio, let checkedSources else { return }
            audio.whenQueueReady { [weak audio, weak checkedSources, weak ready] in
                guard let audio, let checkedSources, let ready else { return }
                audio.rehydrateLocalFileUrls { item in
                    item.localAudioResolutionPolicy == .verifiedSource
                        ? checkedSources.resolve(item) : ready.localUrl(for: item.id)
                }
                checkedSources.scheduleRefresh(files: ready.downloadedFiles)
            }
        }

        // The storage limit's inputs. Facts are fetched only when a limit is set.
        download.storageContext = { [weak podcast, weak player, weak settings] guids in
            guard let podcast, let player, let settings else { return nil }
            let limit = settings.downloadStorageLimitBytes
            guard limit > 0 else {
                return DownloadStorageContext(limitBytes: 0, queuedGuids: [], playingGuid: nil, facts: [:])
            }
            return player.downloadStorageContext(limitBytes: limit,
                facts: podcast.downloadStorageFacts(forGuids: guids))
        }
        // The launch enforcement is registered once `attachesSyncProfile` is decided, below.

        // Fill in the feed metadata a restored snapshot can be missing —
        // description, chapter and transcript URLs. See
        // `AudioManager.rehydrateFeedMetadata(using:)` for how a snapshot ends
        // up without them (a queue-sync / playback-adopt row for an episode
        // with no local `Episode` twin yet) and why nothing else repairs it.
        // Symptom this fixes: Episode Details listed show-notes chapters while
        // the player showed none, for the whole episode.
        //
        // Ordering matches `rehydrateLocalFileUrls` above — after
        // the owned asynchronous queue bootstrap so there are items to
        // repair — and additionally after `PodcastManager`, which owns the
        // library rows being read.
        //
        // ONE batched fetch, not one per item: `episodes(withGuids:)` is a
        // single `FetchDescriptor` over the whole guid list, and the queue
        // routinely holds dozens of
        // items. The resolver closure is then a plain dictionary lookup, so
        // per-item cost stays O(1) and no SwiftData work happens inside it.
        audio.whenQueueReady { [weak audio, weak podcast, weak download] in
            guard let audio, let podcast, let download, launchPersistence.allowsLaunchWriters else { return }
            // Download repair and queue restoration can finish in either order. Retry only
            // when both maps are authoritative; failed restoration cannot authorize eviction.
            download.whenReady { $0.enforceStorageLimit() }
            let restoredIds = [audio.currentItem?.id].compactMap { $0 } + audio.queue.map(\.id)
            if !restoredIds.isEmpty {
                var metadataByGuid: [String: FeedMetadataSnapshot] = [:]
                for episode in podcast.episodes(withGuids: restoredIds) {
                    metadataByGuid[episode.guid] = FeedMetadataSnapshot(
                        episodeDescription: episode.episodeDescription,
                        chaptersUrl: episode.chaptersUrl,
                        chaptersJSON: episode.chaptersJSON,
                        transcriptUrl: episode.transcriptUrl,
                        transcriptType: episode.transcriptType)
                }
                audio.rehydrateFeedMetadata { metadataByGuid[$0] }
            }
        }

        // Apply headphone/remote command action settings at startup
        audio.nextTrackAction = settings.nextTrackAction
        audio.previousTrackAction = settings.previousTrackAction
        
        // Wire media intent donation so episodes appear in Control Center suggestions
        let mediaDonations = MediaIntentDonationService()
        audio.mediaIntentDonor = mediaDonations
        #if os(iOS)
        // Builds 26.8 and 26.9 donated ungated (feed URL as the container identifier); clear what they left in the
        // system store, once, off the launch path.
        Task.detached(priority: .utility) { await mediaDonations.purgeLegacyDonationsOnce() }
        #endif
        
        _audioManager = State(initialValue: audio)
        _settingsManager = State(initialValue: settings)
        _playerManager = State(initialValue: player)
        let subscriptions = SubscriptionManager()
        subscriptions.onServerVerdict = { [weak player] isPro, account in
            player?.recordQueueEntitlement(isPro: isPro, account: account)
        }
        _subscriptionManager = State(initialValue: subscriptions)

        // ── Sync Unlock gate ──
        // Created before any profile is wired. It reads only records already on the device: no network.
        let entitlements = EntitlementStore(defaults: launchDefaults, appStore: StoreKitAppStoreClient())
        entitlements.isPro = { [weak subscriptions] in subscriptions?.isPro ?? false }
        entitlements.profileAccounts = {
            Set(ServerProfile.loadSaved().filter { $0.profileType == .yourpodsPro && !$0.isLocal }
                .compactMap { $0.username.map(EntitlementStore.accountKey) })
        }
        entitlements.activeAccount = { [settings] in EntitlementStore.yourPodsAccount(active: settings.activeProfile) }
        // ── The Ultra account: the active YourPods profile, or a saved one used for Ultra only ──
        // Built here, before the launch rewire below: the gate must already know the Ultra-only account when it is asked about the
        // saved gPodder profile, or a cold launch would admit that client through the Ultra account's persisted verdict and nothing
        // would re-apply the gate. The resolver reads the profiles at every Ultra call, which view rows make, so it reads them
        // through a list decoded once per stored value; the active id and the mode stay `SettingsManager` reads, which the views observe.
        let savedProfileList = SavedProfileListCache(defaults: launchDefaults)
        let ultraAccounts = UltraAccountResolver(dependencies: UltraAccountResolver.Dependencies(
            activeProfile: { [settings] in settings.activeProfileId.flatMap { id in savedProfileList.profiles.first { $0.id == id } } },
            savedProfiles: { savedProfileList.profiles },
            ultraOnlyProfileID: { [settings] in settings.ultraOnlyProfileID },
            setUltraOnlyProfileID: { [settings] in settings.ultraOnlyProfileID = $0 },
            wiredClient: { [weak podcast] in podcast?.currentSyncClient },
            signedInEmail: { FirebaseAuthProvider().currentUserEmail },
            isAccountLocked: { [weak entitlements] in entitlements?.isAccountLocked($0) ?? false },
            makeClient: { SyncClientFactory.makeClient(for: $0) as? YourPodsProClient }))
        entitlements.ultraOnlyAccount = { ultraAccounts.ultraOnlyAccount?.email }
        entitlements.ultraOnlyNeedsSignIn = { ultraAccounts.needsSignIn }
        subscriptions.isUltraOnlyAccount = { email in
            ultraAccounts.ultraOnlyAccount.map { EntitlementStore.isSameAccount(email, as: $0.email) } ?? false
        }
        // An "account pending" answer on an Ultra call locks the Ultra account itself, never the active profile's sync.
        ultraAccounts.onAccountLocked = { [weak entitlements] in entitlements?.recordAccountLocked(account: $0) }
        // A Firebase sign-out leaves the Ultra-only account no client: the store must hear it, or it stays on while every
        // Ultra call finds no client. A sign-in is heard the same way, through `onSignedIn` below, before its session answer
        // (`onUltraAdvisoryChanged`) arrives.
        subscriptions.onSignedOut = { ultraAccounts.noteAccountStateChanged() }
        // The one Firebase sign-in (`SyncSetupConnector.signIn`) reports itself once Firebase authenticated, before its session
        // check, which may fail: an Ultra-only account signed in again has its client at once.
        subscriptions.onSignedIn = { ultraAccounts.noteAccountStateChanged() }
        _ultraAccounts = State(initialValue: ultraAccounts)
        subscriptions.onAccountTier = { [weak entitlements] tier, isPro, account in
            entitlements?.recordAccountTier(tier, isPro: isPro, account: account)
        }
        // The one way a purchase proof reaches our server outside sign-in (the paused row's unlock and the
        // courtesy revoke): a client built for the active YourPods profile, used for this call only and never
        // wired, so a paused profile stays paused until the server's answer unlocks it.
        // `account` is the one the send was started for. If the active profile is no longer that account (the user
        // switched while Apple was being asked), the proof is dropped rather than sent as the new account.
        entitlements.submitProofForActiveAccount = { [settings] proof, account in
            guard let active = EntitlementStore.proofProfile(active: settings.activeProfile, for: account),
                  let client = SyncClientFactory.makeClient(for: active) as? YourPodsProClient else {
                Logger(subsystem: "com.yourpods", category: "entitlements")
                    .info("⟦unlock⟧ the active profile is not the YourPods account this proof was for: dropped, nothing sent")
                throw YourPodsProError.requestCancelled
            }
            return try await client.submitSyncUnlockProof(proof)
        }
        podcast.syncAdmission = entitlements
        _entitlementStore = State(initialValue: entitlements)

        // ── YourPods Ultra sold in the app ──
        // Idle until Settings appears or a purchase is made: creating it sends nothing. Beside the two services it reads.
        let liveOfferDependencies = Self.ultraOfferDependencies(
            settings: settings, subscriptions: subscriptions, entitlements: entitlements,
            // The Ultra account: the active YourPods profile, or a saved one used for Ultra only.
            ultraAccounts: ultraAccounts,
            currentFirebaseUID: { FirebaseAuthProvider().currentUserID })
        #if DEBUG
        // `-ultraOfferPreview <state>`, simulator evidence only: canned dependencies stand in for the account, the server's answer, the
        // price and the purchase, so the real row, sheet and plan line draw from the real policy (`UltraOfferPreview.swift`).
        let offerDependencies = UltraOfferPreview.scenario()
            .map { UltraOfferPreview.dependencies(for: $0, isMac: liveOfferDependencies.isMac) } ?? liveOfferDependencies
        #else
        let offerDependencies = liveOfferDependencies
        #endif
        _ultraOfferModel = State(initialValue: UltraOfferModel(dependencies: offerDependencies))

        // The constructor is idle. Host admission precedes capability overrides, callbacks and refresh.
        isMacUnlockTestHost = NSClassFromString("XCTestCase") != nil
        let macPurchases = MacUnlockPurchaseService(store: entitlements, session: subscriptions,
                                                   revocations: StoreKitMacUnlockRevocationReader())
        macUnlockPurchases = macPurchases
        let macGateProvider: any MacUnlockStateProviding
        #if os(macOS)
        if let authorizationFixture { macGateProvider = authorizationFixture }
        else { macGateProvider = macPurchases }
        #else
        macGateProvider = macPurchases
        #endif
        let macGate = MacFeatureGate(provider: macGateProvider,
            debugOverride: BuildChannelProbe.isDebugBuild, isRunningTests: isMacUnlockTestHost)
        _macFeatureGate = State(initialValue: macGate)
        #if os(macOS)
        _macMenuBarLifecycle = State(initialValue: MacMenuBarLifecycle(isRunningTests: isMacUnlockTestHost,
            player: player, podcast: podcast, settings: settings, definitiveRevocation: { unlocked in
                let records = entitlements.records
                return MacMenuBarRevocationPolicy.isDefinitive(grant: records.macRevenueCatGrant,
                    production: records.macRevocation, sandbox: records.macSandboxRevocation,
                    revokedTransactions: records.macRevokedTransactions,
                    channel: entitlements.channel, gateUnlocked: unlocked)
            }))
        #endif
        let unlockPresenter = MacUnlockPresenter()
        _macUnlockPresenter = State(initialValue: unlockPresenter)
        let transcriptExpectsGenerator = if #available(iOS 26, macOS 26, *) { true } else { false }
        let transcriptComposition = MacTranscriptUIComposition(
            resolver: transcriptResolver,
            checkedSources: checkedSources,
            expectsGenerator: transcriptExpectsGenerator,
            readPreference: { key in launchDefaults.object(forKey: key) as? Bool },
            writePreference: { key, value in launchDefaults.set(value, forKey: key) },
            servicesFactory: {
                let directory = try await SystemTranscriptFileAccess.transcriptDirectory()
                let fileAccess = SystemTranscriptFileAccess()
                if launchPersistence.allowsLaunchWriters { _ = await fileAccess.removeStagingFiles(in: directory) }
                let store = TranscriptLocalFileStore(directory: directory, fileAccess: fileAccess)
                let audioProvider = DownloadedEpisodeAudioProvider(downloadManager: download)
                var generator: (any TranscriptGenerating)?
                let startGate: TranscriptStartGate?
                if #available(iOS 26, macOS 26, *) {
                    let speech = MacTranscriptGenerator(
                        audioProvider: audioProvider,
                        store: store,
                        engine: SpeechAnalyzerTranscriptEngine(),
                        loadLiveDescriptor: { id in try await transcriptResolver.descriptor(for: id) },
                        withSourceLease: { guid, operation in
                            try await download.sourceMetadataStore.withSourceLease(guid: guid, operation: operation)
                        },
                        progressCoalescer: DevicePlatform.current == .iOS
                            ? TranscriptProgressCoalescer(interval: TranscriptProgressCoalescer.iOSInterval) : nil)
                    generator = speech
                    #if os(iOS)
                    startGate = { episode in
                        let model = await speech.languageModelToDownload(for: episode)
                        return SpeechModelDownloadPolicy.decide(modelToDownload: model, displayLocale: .current,
                            policy: settings.autoDownloadNetworkPolicy,
                            isExpensive: download.networkMonitor?.isExpensive ?? false,
                            isConnected: download.networkMonitor?.isConnected ?? true, platform: .current)
                    }
                    Logger(subsystem: "com.yourpods", category: "transcription").info("On-device transcript generator prepared on iOS")
                    #else
                    startGate = nil
                    #endif
                } else {
                    startGate = nil
                }
                #if os(iOS)
                if #available(iOS 26, *), let inner = generator {
                    generator = BackgroundTranscriptJobRunner(inner: inner, scheduler: ContinuedProcessingScheduler(),
                        title: { (String(localized: "transcription.background.title", defaultValue: "Transcribing Episode"), $0.episodeTitle) })
                }
                #endif
                let indexer = DownloadedPublisherTranscriptIndexer(localFiles: store,
                    inputIdentity: { episode in await audioProvider.inputIdentity(for: episode) },
                    loadLiveDescriptor: { id in try await transcriptResolver.descriptor(for: id) },
                    fetch: { url, type in await TranscriptService.shared.fetchTranscript(url: url, type: type) },
                    // The automatic fetch is free and honours P3 like every other request:
                    // a podcast's own privacy mode wins, else the global P3 switch.
                    prefetchPolicy: { id in
                        var podcastPrivacyMode: Bool?
                        do {
                            let context = try await transcriptResolver.transcriptDownloadContext(
                                for: PlaybackEpisodeIdentity(feedURL: id.feedURL, guid: id.guid))
                            podcastPrivacyMode = context?.privacyModeOverride
                        } catch {
                            // The podcast's choice is unknown: fail closed rather than ask a third party.
                            return .skipPrivate
                        }
                        return PublisherTranscriptPrefetchPolicy.decide(podcastPrivacyMode: podcastPrivacyMode,
                            globalP3Enabled: settings.p3Enabled)
                    },
                    withSourceLease: { guid, operation in
                        try await download.sourceMetadataStore.withSourceLease(guid: guid, operation: operation)
                    })
                return MacTranscriptServices(generator: generator, localFiles: store, publisherIndexer: indexer,
                    startGate: startGate)
            })
        download.onVerifiedDownloadCompleted = { [weak transcriptComposition] completion in
            transcriptComposition?.recordVerifiedDownload(completion)
        }
        _macTranscriptComposition = State(initialValue: transcriptComposition)
        _transcriptPresentation = State(initialValue: transcriptComposition)
        #if os(macOS)
        if !isMacUnlockTestHost {
            subscriptions.onCurrentCustomerSnapshot = { [weak macPurchases] context, info in
                Task { await macPurchases?.handleCurrentCustomerSnapshot(context, info) }
            }
        }
        #endif
        _podcastManager = State(initialValue: podcast)
        _podcastImporter = State(initialValue: importer)
        _navigationState = State(initialValue: navState)
        _downloadManager = State(initialValue: download)

        // ── Chapter artwork: the coordinator drives itself from
        // playback and pushes boundary crossings into AudioManager's Now
        // Playing / lock-screen artwork. `attach` wraps `audio.onItemChanged`
        // rather than replacing it — PlayerManager's own handler (just set
        // above, via PlayerManager.init) must keep running. Not gated behind
        // `#if os(iOS)`: ChapterArtworkView supports AppKit too, so macOS gets
        // chapter-following artwork the same as iOS.
        let chapterCoord = ChapterCoordinator()
        chapterCoord.attach(to: audio)
        _chapterCoordinator = State(initialValue: chapterCoord)
        
        // Wire sleep timer to pause playback on expiry: through the player manager, which closes the listening segment and
        // pushes the final position. It may outlive a manual pause, so a paused episode is left alone.
        let sleepTimer = SleepTimerManager()
        sleepTimer.onTimerExpired = { [weak player] in
            _ = player?.pauseIfMeantToPlay(source: "sleep timer")
        }
        // A deadline that passed while paused (the app suspended) must not pause a play the listener has just started.
        sleepTimer.isMeantToPlay = { [weak player] in player?.isMeantToPlay ?? false }
        _sleepTimerManager = State(initialValue: sleepTimer)

        // Contextual tips: bound now so the Settings switch works from the first frame; TipKit is configured by the root `.task`.
        TipsCenter.shared.bind(settings: settings)
        #if os(iOS)
        let autoSleepCoordinator = AutoSleepCoordinator(
            settings: settings,
            sleepTimer: sleepTimer,
            defaults: launchDefaults,
            isPlaying: { [weak player] in player?.isPlaying == true },
            isCarPlayConnected: { [weak carPlay = CarPlayService.shared] in carPlay?.isConnected ?? false }
        )
        CarPlayService.shared.autoSleepCoordinator = autoSleepCoordinator
        // No tip while CarPlay is connected. CarPlayService names only a generic hook; the tips code stays out of it.
        CarPlayService.shared.connectionChanged = { TipsCenter.shared.setCarPlayConnected($0) }
        #else
        let autoSleepCoordinator = AutoSleepCoordinator(
            settings: settings,
            sleepTimer: sleepTimer,
            defaults: launchDefaults,
            isPlaying: { [weak player] in player?.isPlaying == true }
        )
        #endif
        _autoSleepCoordinator = State(initialValue: autoSleepCoordinator)
        launchPersistence.performLaunchWrites { autoSleepCoordinator.startObserving() }
        
        // Wire "DriftOff Mode": when active, stop after current episode
        audio.shouldAutoAdvanceToNextEpisode = { [weak sleepTimer] in
            guard let sleepTimer else { return true }
            if sleepTimer.stopAfterCurrentEpisode {
                sleepTimer.cancelEndOfEpisode()
                return false
            }
            return true
        }
        
        // ── Wire sync client from saved active profile ──
        // ─── YourPods Pro ──────────────────────────────────────────────────
        // Firebase is configured at every launch. It makes no network call until a YourPods
        // sign-in or a share (App Check token auto-refresh is off in the Info.plist, see
        // FirebaseLaunchTrafficTests). Vault Mode and gPodder sync never use it.
        // See: https://opensource.yourpods.app
        // ───────────────────────────────────────────────────────────────────
        if launchPersistence.allowsLaunchWriters,
           FirebaseBootstrap.hasUsableConfiguration {
            AppCheck.setAppCheckProviderFactory(ShareAppCheckProviderFactory())
            FirebaseApp.configure()
        } else {
            Logger(subsystem: "com.yourpods", category: "sync").info("No usable GoogleService-Info.plist — Firebase not initialized (Vault/gPodder-only mode)")
        }
        
        // A Mac test host launches signed out: its process is the developer's real Mac app,
        // and attaching would sync their real account on every test run.
        attachesSyncProfile = SyncLifecyclePolicy.attachesSyncProfileAtLaunch(
            platform: .current, isTestHost: NSClassFromString("XCTestCase") != nil)
        if !attachesSyncProfile {
            Logger(subsystem: "com.yourpods", category: "sync").info("⟦mac-sync⟧ test host: launching signed out, no sync profile attached")
        }
        // Launch comes before readiness, when enforcing does nothing: enforce once the manager is ready. Not in a Mac
        // test host, which is the developer's real app: the eviction deletes files.
        if attachesSyncProfile {
            download.whenReady { $0.enforceStorageLimit() }
        }
        // The first-26.10-launch record is taken before any profile is wired, and only where a launch
        // attaches one: a Mac test host's process is the developer's real app and must write nothing.
        // The stamp is irreversible, so on iOS it waits until the defaults can be read: before the first
        // unlock after a reboot `UserDefaults` reads return nothing, and a 26.9 syncing user would be
        // stamped "no sync profile" for good. Readability is asked of the store file, which has the
        // defaults' protection class, and never of the device's lock state: once unlocked since the
        // restart, a background launch with the phone locked reads everything and must stamp. A skipped
        // stamp is retried in this process at the first `.active` (see the scene-phase handler): iOS
        // suspends a background-launched app, so the user's open resumes it and `init` does not run again.
        #if os(iOS)
        let defaultsReadable = liveStoreURL.map { StoreHealthProbe.storeIsReadable(storeURL: $0) } ?? false
        #else
        let defaultsReadable = liveStoreURL != nil
        #endif
        // ── Migrate passwords from UserDefaults to Keychain (until nothing is left) ──
        // Deferred while the defaults are unreadable: they read as empty then, and a stamp would end it for good.
        launchPersistence.performLaunchWrites {
            KeychainHelper.migrateFromUserDefaultsIfNeeded(defaultsReadable: defaultsReadable)
            KeychainHelper.migratePodcastIndexCredsFromUserDefaultsIfNeeded(defaultsReadable: defaultsReadable)
        }
        if attachesSyncProfile, defaultsReadable {
            entitlements.recordFirstLaunch(hasSyncProfile: ServerProfile.loadSaved().contains { !$0.isLocal })
            // Behind the same guard: the saved profiles read as none before the first unlock, and an
            // unguarded prune would forget every account's verdict.
            entitlements.pruneAccountVerdicts()
            EpisodeActionSyncService.removeUndrainedPendingPushes(savedProfiles: ServerProfile.loadSaved())
        } else if attachesSyncProfile {
            entitlements.deferFirstLaunchRecords()
        }
        var shareAuthProvider: any AuthProvider = FirebaseAuthProvider()
        if attachesSyncProfile, let activeId = settings.activeProfileId,
           let active = ServerProfile.loadSaved().first(where: { $0.id == activeId }),
           !active.isLocal {
            let authProvider = FirebaseAuthProvider()
            if let client = SyncClientFactory.makeClient(for: active, authProvider: authProvider) {
                podcast.setSyncClient(client, deviceId: active.deviceId)
                if active.profileType == .yourpodsPro {
                    // The launch client's provider also signs enhanced shares below (25/day tier via Bearer instead of 5/day App Check).
                    shareAuthProvider = authProvider
                }
            }
        }
        // The share builder, for every profile: it must see the Ultra account resolver, and a Vault or gPodder listener's builder is
        // the one that needs to (a share is then not tied to the saved YourPods account used for Ultra only).
        // A new provider unless the active profile is YourPods is what the static default uses, so with the mode absent nothing changes.
        if attachesSyncProfile {
            ShareLinkBuilder.shared = ShareLinkBuilder(
                tokenProvider: FirebaseAppCheckTokenProvider(), client: ShareClient(), authProvider: shareAuthProvider,
                signsOrdinaryShares: { await MainActor.run { ultraAccounts.ultraOnlyAccount == nil } })
        }

        // Re-apply the gate whenever the unlock state changes: a lock unwires the client, so
        // cancel the sync still running with it; an unlock wires the profile again and syncs at once. A verdict about the
        // Ultra-only account (locked, unlocked) changes what Ultra may call, so the resolver is told first, before any profile work.
        entitlements.onSyncAccessChanged = { [weak podcast, weak player, weak download, weak entitlements, weak subscriptions] in
            ultraAccounts.noteAccountStateChanged()
            guard let podcast else { return }
            let result = podcast.reconcileSyncAccess(activeProfile: settings.activeProfile) {
                SyncClientFactory.makeClient(for: $0)
            }
            if result == .paused { podcast.cancelActiveSync() }
            guard result == .resumed, let player, let download else { return }
            // A YourPods account that just bought Pro in the app is still `pending` on the server until RevenueCat's
            // webhook lands, so an immediate sync would meet `403 account pending`. Inside that window the sync waits for
            // the session to say pro; otherwise it runs at once. Either way it is one `refreshAndSync`.
            let account = settings.activeProfile?.username
            let finishingPurchase = account.map { entitlements?.isFinishingProPurchase(account: $0) ?? false } ?? false
            let api = podcast.currentSyncClient as? YourPodsProClient
            Task {
                await ProConfirmation.syncWhenServerConfirmsPro(
                    finishingPurchase: finishingPurchase, api: api,
                    sleep: { try await Task.sleep(for: $0) },
                    isStillCurrent: {
                        account.map { EntitlementStore.proofProfile(active: settings.activeProfile, for: $0) != nil } ?? false
                    },
                    apply: { subscriptions?.applyServerSession($0) },
                    sync: {
                        // Under Ask the conflicts come back to the caller; dropping them would never show the sheet.
                        let conflicts = await podcast.refreshAndSync(
                            playerManager: player, downloadManager: download,
                            settingsManager: settings, strategy: settings.syncConflictStrategy)
                        player.deliverConflicts(conflicts, strategy: settings.syncConflictStrategy)
                    })
            }
        }

        // Restore persisted episode action map — actions will be applied
        // in a deferred .task modifier (see body) to avoid holding SQLite
        // write locks during init, which causes 0xDEAD10CC kills.
        launchPersistence.performLaunchWrites {
            podcast.loadActionMap()
            podcast.loadConflictCounts()
            podcast.loadOutbox()
            // Hidden episodes live in their own persisted set (they used to be
            // expressed as `isPlayed`, which SwiftData restored for free). Without
            // this, every hide expires when the app quits.
            podcast.loadHiddenGuids()
            // Favorites live in their own persisted set for the same reason, and
            // have never had a model column to fall back on — without this call a
            // user's stars vanish at every quit. `loadHiddenGuids` shipped with no
            // caller for months and went unnoticed precisely because hiding also
            // wrote `isPlayed`; favorites has no such accidental backup.
            podcast.loadFavoriteGuids()
        }

        // ── Wire service singletons ──
        
        // Network monitor for autodownload gating + UI connectivity state
        let network = NetworkMonitor()
        podcast.networkMonitor = network
        download.networkMonitor = network
        audio.networkMonitor = network
        audio.subscribeToConnectivityRestoration()
        _networkMonitor = State(initialValue: network)

        // Translation records, bound to the active YourPods profile only while it may
        // write Pro sync: the free Sync tier shares `.yourpodsPro`, and its translations stay local. The store reads
        // lazily, so nothing here touches the disk or `UIApplication`.
        if let translationsDirectory = TranslationRecordStore.defaultDirectory() {
            podcast.translations = TranslationLibrary(store: TranslationRecordStore(directory: translationsDirectory), settings: settings)
        } else {
            Logger(subsystem: "com.yourpods", category: "translation").error("Translations: no Application Support directory — nothing will be saved")
        }

        // ── YourPods Ultra (26.10.1): the store, its scheduler, and the signals that drive them ──
        // Dark until `/auth/session` answers `ultra: true` for the Ultra account: the store stays disabled and
        // the scheduler stopped, so nothing here sends a request. `api` is resolved per call through the resolver, so a profile
        // switch or the Ultra-only mode re-points it, and it is never the wired client of a gPodder or Vault profile.
        // `library` skips a podcast SwiftData has already deleted or detached: reading its fields traps (`Podcast.effectiveSettings` guards the same way).
        let ultraScheduler = UltraRefreshScheduler()
        let ultra = UltraStore(
            api: { ultraAccounts.ultraAPI() },
            library: { [weak podcast] in
                (podcast?.subscriptions ?? []).compactMap { subscription -> UltraLibraryEntry? in
                    guard subscription.modelContext != nil, !subscription.isDeleted else { return nil }
                    // A private or paid feed is never Ultra's to ask about: its address stays on the device.
                    guard !UltraFeedPrivacy.isPrivateFeed(subscription.url, requiresLogin: subscription.requiresAuth) else { return nil }
                    return UltraLibraryEntry(url: subscription.url, title: subscription.title)
                }
            },
            isConnected: { network.isConnected },
            podcastSettings: { [weak podcast] feedUrl in
                guard let subscriptions = podcast?.subscriptions else { return nil }
                // Exact string first: this runs whenever the reader's tracked source inputs recompute, and the descriptor's feed URL
                // is normally the subscription's own string. The feed-key scan is only the fallback.
                if let exact = subscriptions.first(where: { $0.modelContext != nil && !$0.isDeleted && $0.url == feedUrl }) {
                    return exact.settings
                }
                guard let key = UltraFeedKey.key(feedUrl) else { return nil }
                return subscriptions.first { $0.modelContext != nil && !$0.isDeleted && UltraFeedKey.key($0.url) == key }?.settings
            },
            settingsManager: settings,
            subscriptionManager: subscriptions,
            scheduler: ultraScheduler, defaults: launchDefaults,
            recordsTierVerdict: { ultraAccounts.ultraOnlyAccount == nil })
        ultraScheduler.store = ultra
        ultraScheduler.refresh = { [weak ultra] in await ultra?.refresh() }
        // The done marks of moments and topics played to their end: kept per account in UserDefaults and replayed at
        // YourPods sync (`ProSyncOrchestrator`, through `player`). Posting waits for the Ultra flag, so a profile that lost it sends nothing.
        // The finished-clip hook that records and posts a mark is wired with the run player.
        player.ultraPlayedOutbox = UltraPlayedOutbox(
            defaults: launchDefaults,
            account: { [weak ultra] in ultra?.account },
            isEnabled: { [weak ultra] in ultra?.isEnabled ?? false })
        // ── YourPods Ultra ratings: the listener's votes, sent after a tap and at YourPods sync, only while Ultra is on ──
        // The book keeps each account's votes in UserDefaults, keyed by the account the store reads at every use. The store holds the
        // book (a read merges the served votes into it) and the player manager holds the outbox (the Pro orchestrator drains it beside
        // the done marks); the book holds neither, so each closure names the root objects weakly. A tap drains at once through the
        // Ultra account's client. A 409 re-reads the episode, and a 403 `ratings_closed` hides the thumbs until a read opens them again.
        // The thumbs row is the only writer and only the drain calls the feedback route, so nothing is sent while ratings are closed.
        let ultraVotes = UltraVoteBook(defaults: launchDefaults, account: { [weak ultra] in ultra?.account })
        ultra.voteBook = ultraVotes
        let ultraVoteOutbox = UltraVoteOutbox(book: ultraVotes, isEnabled: { [weak ultra] in ultra?.isEnabled ?? false })
        ultraVoteOutbox.onStale = { [weak ultra] target in
            Task { @MainActor in await ultra?.rereadEpisode(for: target) }
        }
        ultraVoteOutbox.onClosed = { [weak ultra] in ultra?.ratingsDidClose() }
        player.ultraVoteOutbox = ultraVoteOutbox
        ultraVotes.onWrite = { [weak player, weak ultra] in
            guard let account = ultra?.account else {
                Self.logger.notice("⟦ULTRA⟧ vote not sent now: no Ultra account")
                return
            }
            Task { @MainActor in
                await player?.ultraVoteOutbox?.drain(using: ultraAccounts.voteAPI(), boundTo: account)
            }
        }
        // Follows the server cannot see: in Ultra-only mode the library lives elsewhere, so a podcast that
        // leaves it by a removal event (an unsubscribe here, or a completed pull that removed it) is recorded under the Ultra-only
        // account, and the after-sync pass ends its follow, only if the server's own follows list names it. The hook only observes:
        // with the mode absent, or under a YourPods profile (where the server prunes follows itself), nothing is recorded.
        let unfollows = UltraUnfollowOutbox(
            defaults: launchDefaults,
            account: { [weak ultra] in ultra?.account },
            isEnabled: { [weak ultra] in ultra?.isEnabled ?? false })
        podcast.onSubscriptionsLeftLibrary = { [weak unfollows] urls, _ in guard let account = ultraAccounts.ultraOnlyAccount?.email else { return }; urls.forEach { unfollows?.record(feedUrl: $0, account: account) } }
        _ultraUnfollowOutbox = State(initialValue: unfollows)
        // The after-sync pass: in Ultra-only mode no orchestrator drains the outboxes above, so the sync
        // entry point runs this once the profile's orchestrator returns. It does nothing with the mode absent or under a YourPods
        // profile, where `ProSyncOrchestrator` drains. The outboxes are read at each run, from the player manager that holds them.
        // The unfollows drain third, against the store's follows list once it has loaded, and an unfollow that leaves asks for the
        // follows list again. "In the library" is the active profile's own set, never `subscriptions`: mid-sync, with the store
        // emptied, that list keeps the rows the pull just removed, and the drain would read them as subscribed again. With no active
        // profile the library is not known (nil), and the unfollows wait.
        let ultraAfterSyncPass = UltraAfterSyncPass(
            accounts: ultraAccounts,
            playedOutbox: { [weak player] in player?.ultraPlayedOutbox },
            voteOutbox: { [weak player] in player?.ultraVoteOutbox },
            unfollowOutbox: { [weak unfollows] in unfollows },
            follows: { [weak ultra] in guard let ultra, ultra.followsLoaded else { return nil }; return ultra.follows },
            libraryKeys: { [weak podcast] in guard let podcast, podcast.activeProfileId != nil else { return nil }; return Set(podcast.activeProfileSubscriptionUrls.compactMap(UltraFeedKey.key)) })
        ultraAfterSyncPass.onUnfollowed = { [weak ultra] in ultra?.scheduler.kick() }
        podcast.afterSyncPass = { [weak ultraAfterSyncPass] in await ultraAfterSyncPass?.run() }
        _ultraAfterSyncPass = State(initialValue: ultraAfterSyncPass)
        // ── Saved lists, "Playlists": one JSON file per list, on every device, synced on YourPods Pro ──
        // The player manager holds the engine: the Pro orchestrator runs its pass before the queue push, and the views reach it
        // there. `attach` wires the listener's edits and Up Next's clip_not_found drops to ask for a pass; the Ultra signal is
        // wired with the session hooks below. No directory, no lists: the step and the views then find no engine.
        if let listsDirectory = SavedListFileStore.defaultDirectory() {
            let savedLists = SavedListLibrary(store: SavedListFileStore(directory: listsDirectory))
            let savedListEngine = SavedListSyncEngine(library: savedLists)
            savedListEngine.attach(to: player)
            // Assigning engine.gate here enables the post-edit pass.
            // That gate's binding names the account by `SavedListAccountKey` (`savedListEngine.accountKey(for:)`), and its
            // `isCurrent` compares that key, as the Pro sync step does: never the email.
            // The read runs after init returns, so launch never waits on the disk. Until it has read, the engine skips its pass
            // and an edit stays in memory beside what it reads; a directory it cannot read (before first unlock) leaves it unloaded.
            Task { @MainActor in await savedLists.load() }
        } else {
            Logger(subsystem: "com.yourpods", category: "lists").error("Saved lists: no Application Support directory — playlists are off")
        }
        // The run player: a moment or a topic as a run of parts on the segment seam, over the player manager as its
        // engine and the audio manager as the chime's. The player manager owns it and routes segment events, Play and seeks through
        // it; a finished run marks itself done in the store at once and posts through the outbox, but only while Ultra is on
        // (`UltraStore.clipFinished`): a free example's clip, played without it, makes no mark. Every closure names the root
        // objects weakly: the player manager holds this player. The announcer waits only while the app is in the foreground, read
        // from the scheduler's flag (fed by the scene phase, and on the Mac by the app delegate), never from `UIApplication`.
        let ultraPlayer = UltraRunPlayer(
            engine: player,
            cue: audio,
            announcer: UltraJumpAnnouncer(isActive: { [weak ultraScheduler] in ultraScheduler?.isForeground ?? false }),
            settings: {
                UltraRunSettings(jumpNote: settings.ultraTopicJumpNote, jumpSound: settings.ultraTopicJumpSound,
                                 nextLeavesTopic: settings.ultraTopicNextLeavesTopic)
            },
            resumeListener: { [weak player] in player?.play() },
            currentItemId: { [weak audio] in audio?.currentItem?.id },
            localFile: { [weak download] in download?.localUrl(for: $0) },
            account: { [weak ultra] in ultra?.account },
            onFinished: { [weak ultra, weak player] finished, account in
                ultra?.clipFinished(finished.clipId, account: account, outbox: player?.ultraPlayedOutbox,
                                    using: ultraAccounts.ultraAPI())
            },
            protectLoad: { [weak audio] in audio?.advanceProtection(name: $0) },
            shouldResumeAfterNaturalEnd: { [weak player, weak sleepTimer] in
                guard sleepTimer?.isAutomaticallyArmed == true else { return true }
                return !(player?.consumeAutoAdvanceVeto() ?? false)
            })
        player.ultraRun = ultraPlayer
        // Up Next's clip rows play through the driver: the engine's one way in for a clip row ends at the
        // router, which decides nothing itself. The player manager owns the driver (the run player reaches it only through a weak
        // closure), so the router holds it weakly too. The measured length stays a closure so the player manager never names the store.
        let upNextDriver = UltraUpNextDriver(host: player, runner: ultraPlayer)
        player.upNextDriver = upNextDriver
        audio.clipRowRouter = { [weak upNextDriver] row, entry in upNextDriver?.enter(row, entry) }
        player.measuredDurationLookup = { [weak ultra] row in
            guard let subject = UltraSubject(podcastUrl: row.podcastUrl, guid: row.queueClip?.episodeGuid, audioUrl: row.audioUrl) else { return nil }
            return ultra?.episode(for: subject)?.measuredDurationSec
        }
        // Up Next's clip rows: whether Ultra is on, and Mark Done on a clip row, which records the clip into
        // the store and the outbox as the run player's finished-clip hook above does, with no flag check of its own: a clip row is
        // queued only while Ultra is on (`canQueueClips`), and one restored at launch before the session answers is an Ultra
        // account's own, whose mark is recorded and waits for the flag (the outbox's drain is gated). The same goes for an account that had Ultra
        // and lost it: it keeps the clip rows it restores, and Mark Done on one files a done mark that waits in the outbox, unsent,
        // because the drain is gated on the flag.
        player.ultraIsEnabled = { [weak ultra] in ultra?.isEnabled ?? false }
        player.markClipDone = { [weak ultra, weak player] clipId in
            // No account, no mark: the run player drops a done mark the same way (`markDone`).
            guard let account = ultra?.account else {
                Self.logger.notice("⟦CLIPROW⟧ done mark for \(clipId, privacy: .public) not recorded: no Ultra account")
                return
            }
            ultra?.markPlayedLocally(clipId: clipId)
            player?.ultraPlayedOutbox?.recordAndSend(clipId: clipId, account: account,
                                                     using: ultraAccounts.ultraAPI())
        }
        // A run that is playing ends when Ultra turns off for good or the account changes (never on a client reinstall: the store
        // decides). Stopping it never marks the clip done. The clip rows in Up Next go with it, locally only.
        ultra.onRunMustEnd = { [weak ultraPlayer, weak player] in
            ultraPlayer?.stop()
            player?.dropClipRowsLocally()
        }
        // Everything Ultra keeps on this device for an account, in one routine: deleting the Ultra-only
        // account's profile from the profile list retires it (signs it out, clears the mode, clears this), and the purge will clear
        // it. Built once the store, the outboxes and the run player exist. The run stops before its rows go. The showcase list stays.
        player.ultraDeviceState = UltraDeviceState(parts: UltraDeviceState.Parts(
            accounts: ultraAccounts, store: ultra,
            playedOutbox: { [weak player] in player?.ultraPlayedOutbox },
            voteBook: ultraVotes, unfollowOutbox: unfollows,
            stopRun: { [weak ultraPlayer] in ultraPlayer?.stop() },
            dropClipRows: { [weak player] in player?.dropClipRowsLocally() },
            dropCachedFiles: {
                await TranscriptService.shared.removeCachedUltraTranscripts()
                await ChapterService.shared.clearUltraMemo()
            },
            dropLocalUltraCopies: { [weak player, weak podcast] purgedAt in
                player?.savedListEngine?.library.removeUltraClipsFromDeviceOnlyLists()
                await podcast?.translations?.dropUnboundUltraText(stampedAtOrBefore: purgedAt)
            }))
        // Deleting Ultra history: the Settings control's call, and every session answer's
        // `ultraPurgedAt` (the Ultra-only account's included: its session check ends in the same `applyServerSession`). A new purge
        // time clears this device's Ultra state for that account through the routine above, keeping writes made after the purge.
        let purger = UltraHistoryPurger(dependencies: UltraHistoryPurger.Dependencies(
            api: { ultraAccounts.accountAPI() },
            account: { [weak ultra] in ultra?.account },
            clear: { [weak player] account, purgedAt in
                await player?.ultraDeviceState?.clearAfterPurge(account: account, purgedAt: purgedAt) ?? false
            },
            defaults: launchDefaults,
            // After a whole clear, the purged moments still in Pro-synced lists, the queue and translations go at a re-read: lists
            // holding clips are marked, and one sync runs through `refreshAndSync` (as `runSync` below). Never in a Mac test host.
            rereadSynced: { [weak podcast, weak player, weak download, attachesSyncProfile] in
                guard attachesSyncProfile else { return }
                player?.savedListEngine?.library.markClipListsForReread()
                Task { @MainActor in
                    guard let podcast, let player, let download else { return }
                    Self.logger.notice("⟦ULTRA⟧ purge cleared: one sync to read the synced lists, queue and translations again")
                    let strategy = settings.syncConflictStrategy
                    let conflicts = await podcast.refreshAndSync(playerManager: player, downloadManager: download,
                                                                 settingsManager: settings, strategy: strategy)
                    player.deliverConflicts(conflicts, strategy: strategy)
                }
            }))
        player.ultraHistoryPurger = purger
        subscriptions.onUltraPurgeTime = { [weak purger] purgedAt, account in
            Task { @MainActor in await purger?.purgeTimeArrived(purgedAt, account: account) }
        }
        // And on a return to the foreground, at most once per 10 minutes, as the web: the session is asked for the signed-in YourPods
        // account and only its `ultraPurgedAt` goes to the purger. The answer is never applied as a session.
        _ultraPurgeRecheck = State(initialValue: UltraPurgeRecheck(dependencies: UltraPurgeRecheck.Dependencies(
            account: { ultraAccounts.accountKey },
            api: { ultraAccounts.accountAPI() },
            deliver: { [weak purger] purgedAt, account in await purger?.purgeTimeArrived(purgedAt, account: account) },
            now: { Date() })))
        // What's New and News: the gate is read from the live settings at every read and before every request, so
        // News from YourPods off, a sign-out or a switch to Vault hides news at once. Building it reads only the bundled snapshot.
        _announcementStore = State(initialValue: AnnouncementStore(gateInputs: { AnnouncementGateInputs.read(from: settings) },
                                                                   cache: .standard,
                                                                   snapshot: { segment in AnnouncementSnapshot.appSnapshot(forSegment: segment) },
                                                                   appVersion: SettingsManager.bundleMarketingVersion))
        // The one coordinator that sets and clears the Ultra-only mode, reached through its sheets in Settings, the plan row,
        // the profile list and the setup flow. Not in a Mac test host, which is the developer's real app and must write nothing. Its
        // sync is one `refreshAndSync` with the listener's strategy, as `SyncSetupView` builds `runFirstSync`; its Ultra flag is the
        // store's advisory, which names the account it is for.
        if attachesSyncProfile {
            player.ultraMode = UltraModeCoordinator(dependencies: UltraModeCoordinator.Dependencies(
                accounts: ultraAccounts, settings: settings, podcasts: podcast, entitlements: entitlements, subscriptions: subscriptions,
                defaults: launchDefaults, ultraAdvisory: { [weak ultra] in ultra?.advisory ?? (false, nil) },
                runSync: { [weak podcast, weak player, weak download] in
                    guard let podcast, let player, let download else { return }
                    let strategy = settings.syncConflictStrategy
                    let conflicts = await podcast.refreshAndSync(playerManager: player, downloadManager: download,
                                                                 settingsManager: settings, strategy: strategy)
                    player.deliverConflicts(conflicts, strategy: strategy)
                }))
        }
        // The chapter coordinator reaches Ultra's chapters file through the store's provider witnesses (it holds the store weakly), and
        // the playing item's chapters resolve again when Ultra's files change: results arriving, a file moving, Ultra ending. Both are
        // wired before the launch seed below can enable the store. The hook only schedules; the coordinator decides whether anything
        // changed for the playing item.
        chapterCoord.setUltraProvider(ultra)
        ultra.onFilesChanged = { [weak chapterCoord, weak audio] in
            Task { @MainActor in await chapterCoord?.ultraFilesChanged(currentItem: audio?.currentItem) }
        }
        // The transcript reader reaches Ultra only through this lookup: the pick, the settings levels and the file
        // address, so no reader names the store. The composition was built before the store, so the lookup is
        // handed over here, before the launch seed below can enable it.
        transcriptComposition.ultraLookup = ultra.transcriptLookup()
        _ultraRun = State(initialValue: ultraPlayer)
        // The two inputs of the store's predicate arrive in either order; each ends in `reevaluate()`. Each is also a
        // moment to ask the showcase list: the store asks only once both name the same YourPods account, once
        // per session answer, and never for a profile without a YourPods client. The launch seed below starts no read.
        // An answer that changes the account or its Ultra flag has the saved lists holding a moment or a topic read again.
        subscriptions.onUltraAdvisoryChanged = { [weak ultra, weak player] isUltra, account in
            ultra?.advisoryDidChange(isUltra: isUltra, account: account)
            player?.ultraMode?.noteChanged()
            player?.savedListEngine?.ultraAdvisoryChanged(isUltra: isUltra, account: account);
            Task { @MainActor in await ultra?.refreshShowcase() }
        }
        // First, a stored Ultra-only mode that names the profile now active is cleared: it never applies beside its own
        // profile, and would otherwise come back into effect at a later switch. Inside a move's switch this clears it before the
        // coordinator does; the clear re-applies the gate through `ultraAccounts.onChange`, which admits the YourPods client it wired.
        player.onSyncClientChanged = { [weak ultra] in
            Self.clearStoredModeNamingTheActiveProfile(activeProfileID: settings.activeProfileId, accounts: ultraAccounts)
            ultra?.accountDidChange(to: ultraAccounts.accountKey);
            Task { @MainActor in await ultra?.refreshShowcase() }
        }
        // The Ultra-only mode set or cleared, or its account locked, unlocked, signed in or out: a mode change re-applies the Sync
        // Unlock gate, whose answer reads the mode, and the store hears the account again. The same account only
        // re-checks (`reevaluate`), so a repeat fire keeps the rows it loaded and its 429 pause; another account starts over. A
        // re-check that finds Ultra still on takes the enable branch, which bumps the epoch, so a read in flight is dropped when it
        // returns (it is not cancelled). The auth-state listener below adds such repeat fires: at a sign-out the app started, and at a
        // sign-in, where its fire lands right after Firebase signs in, before the session answer enables the store.
        ultraAccounts.onChange = { [weak ultra, weak entitlements, weak ultraAccounts, weak player] change in
            if change == .mode { entitlements?.ultraOnlyModeDidChange() }
            let key = ultraAccounts?.accountKey
            if ultra?.account == key { ultra?.reevaluate() } else { ultra?.accountDidChange(to: key) }
            player?.ultraMode?.noteChanged()
            Task { @MainActor in await ultra?.refreshShowcase() }
        }
        // A sign-out the Firebase SDK forces (a revoked or expired refresh token) passes none of the app's sign-out sites, so the
        // resolver hears every change of signed-in user through the auth-state listener too. The relay
        // only reports, and the resolver does nothing while the mode is not in effect. Firebase calls the listener on the main thread,
        // so the hop runs inline and in order. After `ultraAccounts.onChange`, and after `FirebaseApp.configure()` above. Not in a
        // Mac test host, which is the developer's real app: nothing is listened to there.
        var authStateObservation: (any NSObjectProtocol)?
        if attachesSyncProfile {
            let authStateRelay = UltraAuthStateRelay {
                ultraAccounts.noteAccountStateChanged()
                // The What's New gate reads the Firebase user too (`AnnouncementGateInputs`): its readers are told here.
                settings.firebaseUserDidChange()
            }
            authStateObservation = FirebaseAuthProvider.observeAuthState { email in
                performOnMainActor { authStateRelay.authStateChanged(email: email) }
            }
        }
        self.authStateObservation = authStateObservation
        // A finished sync is a fresh moment to look. The scheduler listens for a sync ending; it never starts one.
        podcast.onSyncCompleted = { [weak ultra] in
            ultra?.scheduler.kick()
        }
        // The launch client was attached before `player.onSyncClientChanged` existed, so its first line has not run: a kill between a
        // move's switch and the coordinator's clear left the stored mode naming the active profile. After
        // `ultraAccounts.onChange`, so the gate and the store hear the clear. Not in a Mac test host, which must write nothing.
        if attachesSyncProfile {
            Self.clearStoredModeNamingTheActiveProfile(activeProfileID: settings.activeProfileId, accounts: ultraAccounts)
        }
        // The launch sync client was attached above, before `player.onSyncClientChanged` existed, so the store has not heard
        // which account is active. Without this its `account` stays nil and the launch session answer can never enable it.
        ultra.accountDidChange(to: ultraAccounts.accountKey)
        #if DEBUG
        // `-ultraOnlyMode on|off`, simulator evidence only: sets or clears the Ultra-only mode through the resolver until the screen that
        // sets it exists (`UltraOnlyModeDebugHook.swift`). After `ultraAccounts.onChange`, so the gate and the store hear the change.
        // Not in a Mac test host, which is the developer's real app and must write nothing.
        if attachesSyncProfile, let request = UltraOnlyModeDebugHook.request() {
            UltraOnlyModeDebugHook.apply(request, accounts: ultraAccounts, saved: savedProfileList.profiles)
        }
        #endif
        _ultraStore = State(initialValue: ultra)
        
        // CarPlay
        #if canImport(CarPlay)
        CarPlayService.shared.podcastManager = podcast
        CarPlayService.shared.playerManager = player
        CarPlayService.shared.audioManager = audio
        CarPlayService.shared.networkMonitor = network
        CarPlayService.shared.chapterCoordinator = chapterCoord
        // Without this, a podcast's episode list in the car ignores Hide Played
        // and shows episodes the user has shelved.
        CarPlayService.shared.settingsManager = settings
        CarPlayService.shared.sleepTimerManager = sleepTimer
        #endif
        
        // Background Refresh. The managers are wired on every platform: the Mac's
        // foreground sync and its Quit save reach them through this service.
        // BGTaskScheduler is iOS-only; the Mac schedules with
        // MacBackgroundRefresh, which its app delegate starts.
        let bgRefresh = BackgroundRefreshService.shared
        bgRefresh.podcastManager = podcast
        bgRefresh.audioManager = audio
        bgRefresh.settingsManager = settings
        bgRefresh.downloadManager = download
        bgRefresh.networkMonitor = network
        bgRefresh.playerManager = player
        // Ultra's scheduler, for the Mac's app delegate: it feeds the foreground flag and reaches the scheduler
        // here, the way it reaches the managers.
        bgRefresh.ultraScheduler = ultraScheduler
        #if os(iOS)
        bgRefresh.registerTasks()
        bgRefresh.scheduleRefresh()
        #endif

        // Badge Service: the unplayed count on the app icon, or on the Dock icon on the Mac,
        // where MacDockBadge installs the setter.
        let badge = BadgeService.shared
        badge.podcastManager = podcast
        badge.settingsManager = settings
        podcast.badgeService = badge
        
        // Watch Connectivity — iOS only (macOS doesn't pair with Apple Watch)
        #if os(iOS)
        let watchService = WatchService.shared
        watchService.audioManager = audio
        watchService.playerManager = player
        watchService.podcastManager = podcast
        watchService.settingsManager = settings
        watchService.startObservingPlaybackState()   // play/pause edges reach the watch, not only item changes
        watchService.startObservingFeedCredentialInputs()   // protected-feed logins follow the iPhone's to the watch
        watchService.startObservingRecentEpisodeInputs()
        audio.whenQueueReady { [weak watchService] in
            watchService?.syncQueueWithSettings()
        }
        watchService.onCustomCommand = { [weak player, weak podcast] command, payload in
            Task { @MainActor in
                switch command {
                case "remove_from_queue", "mark_as_played":
                    if let episodeID = payload["episodeId"] as? String {
                        await player?.handleWatchQueueCommand(command, episodeID: episodeID,
                            feedURL: payload["feedUrl"] as? String,
                            observedAt: (payload["sentAt"] as? TimeInterval).map { Date(timeIntervalSince1970: $0) })
                    }
                case "refresh_queue":
                    watchService.syncQueueWithSettings()
                case "playLatest":
                    if let name = payload["podcastName"] as? String {
                        player?.playLatest(podcastName: name)
                    }
                case "update_progress":
                    if let episodeId = payload["episodeId"] as? String,
                       let position = payload["position"] as? Int {
                        // `sentAt` is the watch's observation instant; absent from
                        // older watch builds, in which case claim none.
                        let sentAt = payload["sentAt"] as? TimeInterval
                        player?.updateProgress(
                            episodeId: episodeId, position: position,
                            observedAt: sentAt.map { Date(timeIntervalSince1970: $0) }
                        )
                        // Same for a position, when the phone has no such episode yet.
                        if let feedUrl = payload["feedUrl"] as? String,
                           podcast?.subscribedEpisode(guid: episodeId) == nil {
                            podcast?.rememberWatchAction(PendingWatchAction(
                                kind: .updateProgress, guid: episodeId, feedUrl: feedUrl, position: position,
                                eventTime: sentAt.map { Date(timeIntervalSince1970: $0) } ?? Date()))
                        }
                    }
                case "request_library":
                    watchService.syncLibrary()
                case "request_episodes":
                    if let feedUrl = payload["feedUrl"] as? String,
                       let podcast = podcast {
                        let feedPodcast = podcast.subscriptions.first(where: { $0.url == feedUrl })
                        let privacyMode = WatchService.effectivePrivacyMode(
                            for: feedPodcast, p3Default: watchService.settingsManager?.p3Enabled ?? false)
                        watchService.sendEpisodes(
                            feedUrl: feedUrl,
                            episodes: WatchService.episodesForFeedPayload(feedPodcast?.episodes ?? [], privacyMode: privacyMode))
                    }
                case "request_recent_episodes":
                    watchService.sendRecentEpisodes()
                default:
                    break
                }
            }
        }
        #endif
        
        // Live Activity — iOS only (Dynamic Island / Lock Screen)
        #if os(iOS)
        LiveActivityService.shared.initialize()
        LiveActivityService.shared.updateWidgetSkipIntervals(
            forward: audio.skipIntervals.forward, backward: audio.skipIntervals.backward)
        // The loaded show's distances, which change with the show, its own setting or a
        // global: `AudioManager` calls this only for a changed pair, from `PlayerManager`'s tracking or `playEpisode`, with
        // or without a view alive (CarPlay and the lock screen auto-advance in the background).
        audio.onSkipIntervalsChanged = { skip in
            LiveActivityService.shared.updateWidgetSkipIntervals(forward: skip.forward, backward: skip.backward)
            // The Watch's remote player labels its skips with the phone's distances (`phoneSkip…` context keys). The
            // context fingerprint includes them, so this pushes once per change and never on a position tick. Deferred:
            // `playEpisode` resolves before it assigns the new item, and an immediate push would carry the old episode
            // with the new distances, then the item change would push again. Run after it, an unchanged context skips.
            Task { @MainActor in WatchService.shared.syncQueueWithSettings() }
        }
        // The skips go through `PlayerManager`, which closes the open listening segment
        // before the jump and reopens it at the target (see `PlayerManager.seekRelative`).
        // So does the pause half of the toggle, which also pushes the final position; the play half is unchanged.
        LiveActivityService.shared.onAction = { [weak audio, weak player] action in
            Task { @MainActor in
                switch action {
                case "togglePlay": if audio?.isPlaying == true { player?.pause() } else { audio?.play() }
                // The loaded show's distances, the same pair the Live Activity's glyphs show.
                case "skipForward": player?.seekRelative(seconds: Double(audio?.skipIntervals.forward ?? SkipIntervals.fallback.forward))
                case "skipBackward": player?.seekRelative(seconds: -Double(audio?.skipIntervals.backward ?? SkipIntervals.fallback.backward))
                default: break
                }
            }
        }

        // Home Screen widget controls. These are AudioPlaybackIntents, so the
        // system runs their perform() in *this* (the app's) process — they reach
        // this handler directly. Awaiting the audio action here means playback is
        // actually playing/paused before the intent completes, which stops iOS
        // from foregrounding the app to "finish" the action (the "tapping the
        // widget opens the app" bug). See WidgetPlaybackBridge.
        let widgetDiagLog = Logger(subsystem: "com.yourpods", category: "widget")
        WidgetPlaybackBridge.shared.handler = { [weak audio, weak player] command in
            // DIAGNOSTIC (temporary): if this line logs, perform() reached the APP
            // process and the live engine is in hand. If it never logs while the
            // widget still opens the app, the intent ran in the extension instead.
            widgetDiagLog.notice("⟦app-handler⟧ \(String(describing: command), privacy: .public) isPlaying=\(audio?.isPlaying ?? false) hasCurrentItem=\(audio?.currentItem != nil)")
            guard let audio else { return }
            switch command {
            case .togglePlay:
                // The pause goes through the player manager (listening segment, final-position push), still synchronous.
                if audio.isPlaying { player?.pause() } else { await audio.resumePlayback() }
            case .skipForward:
                player?.seekRelative(seconds: Double(audio.skipIntervals.forward))
            case .skipBackward:
                player?.seekRelative(seconds: -Double(audio.skipIntervals.backward))
            }
        }
        widgetDiagLog.notice("⟦app-init⟧ widget bridge handler installed \(Bundle.main.bundleIdentifier ?? "?", privacy: .public) build=\(Self.currentBuild, privacy: .public)")  // DIAGNOSTIC (build= proves the running APP binary is the expected build)

        // DIAGNOSTIC (temporary): catch the app being brought to the foreground so we
        // can correlate it with a widget tap. willEnterForeground firing right after a
        // ⟦bridge⟧ log = iOS foregrounded the app to service the intent (the bug).
        NotificationCenter.default.addObserver(forName: UIApplication.willEnterForegroundNotification, object: nil, queue: .main) { _ in
            widgetDiagLog.notice("⟦lifecycle⟧ willEnterForeground")
        }
        NotificationCenter.default.addObserver(forName: UIApplication.didBecomeActiveNotification, object: nil, queue: .main) { _ in
            widgetDiagLog.notice("⟦lifecycle⟧ didBecomeActive")
        }
        #endif

        // Register notification categories for new episode alerts (both platforms).
        launchPersistence.performLaunchWrites { NewEpisodeNotificationService.shared.registerCategories() }

        // ── Siri/Shortcuts intent bridge (replaces the earlier notification observers) ──
        launchPersistence.performLaunchWrites {
            let siriHandler = SiriIntentHandler(
                audio: audio, player: player, settings: settings, sleepTimer: sleepTimer,
                podcastManager: podcast, downloadManager: download, navigationState: navState,
                chapterCoordinator: chapterCoord, playbackResolver: transcriptResolver, importer: importer)
            SiriIntentBridge.shared.handler = { command in
                await siriHandler.handle(command)
            }
            SiriIntentBridge.shared.authorizedHandler = { command, authorization in
                await siriHandler.handle(command, authorization: authorization)
            }
        }

        #if os(macOS)
        macAgentFixture?.start(audio: audio)
        let productionDispatcher: MacAgentDispatcher?
        if !launchPersistence.isMacTestHost, macAgentFixture == nil, authorizationFixture == nil {
            let library = MacAgentLibrary(podcast: podcast, audio: audio, settings: settings, container: container)
            let actions = MacAgentActions(library: library, audio: audio, player: player,
                                          podcast: podcast, sleepTimer: sleepTimer)
            productionDispatcher = MacAgentDispatcher(read: library.read, mutate: actions.execute)
        } else {
            productionDispatcher = nil
        }
        let agentConnections = macAgentFixture == nil ? MacAgentConnections.live(
            isTestHost: launchPersistence.isMacTestHost, gate: macGate, settings: settings,
            podcast: podcast, audio: audio, authorizationFixture: authorizationFixture,
            dispatch: { operation, context in
                guard let productionDispatcher else { return .failure(.unavailable) }
                return await productionDispatcher.dispatch(operation, context: context)
            }, monitorRefunds: {
                Task { await macPurchases.startPassiveRevocationMonitoring() }
            }) : nil
        self.macAgentConnections = agentConnections
        if let agentConnections {
            podcast.discoveryCoordinator.onMacAgentBindingChange = { [weak agentConnections] in
                agentConnections?.refreshAuthority()
            }
            podcast.onMacAgentProfileRemoval = { [weak agentConnections] id in
                agentConnections?.retireProfile(id: id)
            }
        }
        agentConnections?.start()
        #endif

        // ── Chain Live Activity + Watch + CarPlay sync onto existing callbacks ──
        // These services are iOS-only; on macOS the default handlers from PlayerManager suffice.
        #if os(iOS)
        // Watch and CarPlay read the hidden state when building Recently Updated.
        // This batched callback also covers changes that leave the row count unchanged.
        podcast.episodeActionSync.onHiddenChanged = {
            WatchService.shared.sendRecentEpisodes()
            #if canImport(CarPlay)
            CarPlayService.shared.scheduleUpdate(recheckRecent: true)
            #endif
        }

        // PlayerManager.init() already sets these; we wrap them instead of replacing.
        let existingOnItemChanged = audio.onItemChanged
        audio.onItemChanged = { item in
            // Run PlayerManager's existing handler first
            existingOnItemChanged?(item)
            
            // Update watch playback state & queue
            WatchService.shared.updatePlaybackState()
            WatchService.shared.syncQueue(
                autoSyncEnabled: settings.watchSyncEnabled,
                watchSyncCount: settings.watchSyncPodcastLimit,
                watchPositionSyncInterval: settings.watchPositionSyncInterval
            )
            
            // Update CarPlay
            #if canImport(CarPlay)
            CarPlayService.shared.scheduleUpdate()
            #endif
        }
        
        let existingOnCompleted = audio.onEpisodeCompleted
        audio.onEpisodeCompleted = { item in
            // Run PlayerManager's existing handler first
            existingOnCompleted?(item)
            
            // Sync watch after episode completes
            WatchService.shared.syncQueue(
                autoSyncEnabled: settings.watchSyncEnabled,
                watchSyncCount: settings.watchSyncPodcastLimit,
                watchPositionSyncInterval: settings.watchPositionSyncInterval
            )
        }
        
        // Sync watch whenever queue changes (including position updates)
        audio.onQueueChanged = { [weak settings] in
            guard let settings else { return }
            WatchService.shared.syncQueue(
                autoSyncEnabled: settings.watchSyncEnabled,
                watchSyncCount: settings.watchSyncPodcastLimit,
                watchPositionSyncInterval: settings.watchPositionSyncInterval
            )
        }
        #endif

        // Push the Pro queue on Up Next membership or order changes, on every
        // platform. The Watch wiring above stays iOS-only.
        player.installQueueMembershipPush()
        
        // ── Progress tracking timer ──
        // Matches the local-save cadence (5s). Server sync uses its own
        // throttle (user-configured, default 30s). UI progress bar and
        // lock screen / CarPlay now-playing are driven by the separate
        // 0.5s AVPlayer periodic time observer — not this timer.
        launchPersistence.performLaunchWrites {
            Timer.scheduledTimer(withTimeInterval: 5.0, repeats: true) { [weak player] _ in
                Task { @MainActor in
                    player?.syncProgress()
                }
            }
        }

        // ── Diagnostic write instrumentation ──
        // No-op unless the DEBUG_WRITE_INSTRUMENTATION flag is set. Emits a
        // per-interval write/assertion/overlap report so we can see what drives
        // the sustained background disk-write volume before changing anything.
        #if os(iOS)
        WriteInstrumentation.shared.observeContextSaves()
        WriteInstrumentation.shared.startPeriodicEmit(intervalSeconds: 60, reason: "tick") {
            Self.instrumentationFileSizes()
        }
        #endif
    }

    #if os(iOS)
    /// Current on-disk sizes of the SQLite store + its WAL/SHM sidecars and the
    /// app-group preferences plist. Read-only — the instrumentation never writes.
    nonisolated static func instrumentationFileSizes() -> [String: Int64] {
        let fm = FileManager.default
        func size(_ path: String) -> Int64 {
            guard let attrs = try? fm.attributesOfItem(atPath: path),
                  let n = attrs[.size] as? NSNumber else { return 0 }
            return n.int64Value
        }
        var sizes: [String: Int64] = [:]
        let store = modelStoreURL().path
        sizes["store"] = size(store)
        sizes["store-wal"] = size(store + "-wal")
        sizes["store-shm"] = size(store + "-shm")
        if let group = fm.containerURL(forSecurityApplicationGroupIdentifier: "group.com.asecretcompany.yourpods") {
            let prefs = group.appendingPathComponent("Library/Preferences/group.com.asecretcompany.yourpods.plist")
            sizes["appgroup-prefs"] = size(prefs.path)
        }
        // Standard (sandbox) UserDefaults plist — queue persistence + most keys
        // live here, rewritten whole by cfprefsd on each flush.
        if let bundleId = Bundle.main.bundleIdentifier {
            let appSupport = fm.urls(for: .libraryDirectory, in: .userDomainMask).first
            if let prefs = appSupport?.appendingPathComponent("Preferences/\(bundleId).plist") {
                sizes["standard-prefs"] = size(prefs.path)
            }
        }
        return sizes
    }
    #endif
    
    var body: some Scene {
        WindowGroup(id: "main") {
            if launchPersistence.isMacTestHost {
                EmptyView()
            } else {
                ZStack {
                    ContentView()
                        .id(viewTreeId)
                        // Deep link handler for Live Activity + yourpods:// URLs
                        .onOpenURL { url in
                            // "Open in YourPods" and Mac Dock drops hand over a file.
                            if url.isFileURL {
                                Task { await podcastImporter.openFile(at: url) }
                                return
                            }
                            #if os(iOS)
                            LiveActivityService.shared.handleURL(url)   // yourpods://action/...
                            #endif
                            guard let link = DeepLinkParser.parse(url) else { return }
                            // Read as the link arrives, from the closure ContentView wires off the optional Ultra key.
                            let hasUltra = navigationState.isUltraEnabled()
                            Task { @MainActor in
                                var router = DeepLinkRouter.live(podcastManager: podcastManager)
                                router.isUltraEnabled = { hasUltra }   // a screen link to Ultra opens only with Ultra
                                navigationState.apply(await router.resolve(link))
                            }
                        }
                        // Handle Control Center media suggestion taps (INPlayMediaIntent)
                        // iOS-only: INPlayMediaIntent is unavailable on macOS, and
                        // MediaIntentDonationService never donates there, so there
                        // is no suggestion to continue from.
                        #if os(iOS)
                        .onContinueUserActivity("INPlayMediaIntent") { activity in
                            guard let intent = activity.interaction?.intent as? INPlayMediaIntent,
                                  let mediaItem = intent.mediaItems?.first,
                                  let identifier = mediaItem.identifier else {
                                // Fallback: just resume playback
                                audioManager.play()
                                return
                            }
                            // Look up the episode in the library — one bounded predicate fetch. The
                            // `flatMap` this replaced was strictly worse than the deep-link walk beside
                            // it: flatMap cannot short-circuit at all, so it faulted every subscribed
                            // podcast's episodes on EVERY Control Center media-suggestion tap, hit or
                            // miss, on the app-open path. The identifier is `<feedURL>|<guid>` (resolved
                            // exactly, so a mirror feed's copy is never played instead); a bare GUID from
                            // a donation made by an older build still resolves by the lowest-ranked feed.
                            let episode = podcastManager.subscribedEpisode(forMediaItemIdentifier: identifier)
                            if let episode {
                                playerManager.playEpisode(episode)
                            } else {
                                // Episode not in library (unsubscribed?) — resume whatever was playing
                                audioManager.play()
                            }
                        }
                        #endif

                    // Loading overlay during deferred startup save
                    if isApplyingStartupActions {
                        startupLoadingOverlay
                    }
                }
                #if os(iOS)
                .modifier(IOSTranscriptRootHost(composition: macTranscriptComposition, tools: iosTranscriptTools))
                #endif
                #if DEBUG
                // The `-ultraOfferPreview` seam's launch display; it does nothing without the argument. Inside the environment chain below,
                // so what it shows reads the app's environment.
                .modifier(UltraOfferPreview.Host(model: ultraOfferModel))
                // `-ultraChoicePreview <state>`, simulator evidence only: the Ultra choice screen over the root from a canned offer, with
                // every action a no-op (`UltraChoicePreview.swift`). It reads nothing from the app and does nothing without the argument.
                .modifier(UltraChoicePreview.Host())
                #endif
                .environment(audioManager)
                .environment(settingsManager)
                .environment(playerManager)
                .environment(podcastManager)
                .environment(navigationState)
                .environment(sleepTimerManager)
                .environment(downloadManager)
                .environment(networkMonitor)
                .environment(subscriptionManager)
                .environment(entitlementStore)
                .environment(ultraOfferModel)
                .environment(macFeatureGate)
                .environment(macUnlockPresenter)
                .environment(chapterCoordinator)
                .environment(\.transcriptPresentation, transcriptPresentation)
                .environment(\.transcriptGenerator, transcriptPresentation?.transcriptGenerator)
                .environment(\.episodeDragStore, episodeDragStore)
                .environment(\.podcastImporter, podcastImporter)
                // Seed the glass appearance once for the whole tree. The glass
                // modifiers read this key (never SettingsManager directly) so they
                // can never trap; re-applies automatically when the user changes
                // Glass Style because settingsManager is @Observable.
                .environment(\.glassAppearance, settingsManager.glassAppearance)
                // Every scene shares the same optional store; absent keys remain nil in unseeded hosts.
                .environment(\.ultraStore, ultraStore)
                .environment(\.ultraRun, ultraRun)
                .environment(\.savedListLibrary, playerManager.savedListEngine?.library)
                .environment(\.announcementStore, announcementStore)
                .modelContainer(modelContainer)
                .preferredColorScheme(settingsManager.appearance.colorScheme)
                #if os(macOS)
                .environment(macMenuBarLifecycle)
                .environment(macAgentConnections)
                .environment(\.transcriptTools, macTranscriptTools)
                .environment(\.macUnlockSheetHost, MacUnlockSheetHost(presenter: macUnlockPresenter, purchases: macUnlockPurchases, entitlements: entitlementStore))
                .task { await macTranscriptComposition.bootstrapIfNeeded() }
                .modifier(MacMenuBarWindowHost(lifecycle: macMenuBarLifecycle, gate: macFeatureGate, settings: settingsManager))
                .macUnlockSheet(context: .mainWindow, presenter: macUnlockPresenter, purchases: macUnlockPurchases, entitlements: entitlementStore)
                // The unlock sheet reads the key from where `.macUnlockSheet` is applied, which is outside the seed above: seeded again
                // here, for the Data & Privacy screen the sheet links to.
                .environment(\.ultraStore, ultraStore)
                .environment(\.savedListLibrary, playerManager.savedListEngine?.library)
                .modifier(MacWindowHost(importer: podcastImporter, podcastManager: podcastManager, playerManager: playerManager,
                                        downloadManager: downloadManager, settingsManager: settingsManager,
                                        navigation: navigationState, requests: MacMenuRequests.shared))
                // MacWindowHost reads both of these keys where it is applied, which is outside the seeds higher up this chain, and
                // seeds them on the export sheet's window: the same way the seed after `.macUnlockSheet` reaches the unlock sheet.
                .environment(\.ultraStore, ultraStore)
                .environment(\.transcriptPresentation, transcriptPresentation)
                .environment(\.savedListLibrary, playerManager.savedListEngine?.library)
                #endif
                .task {
                    #if os(iOS)
                    ultraStore.scheduler.setForeground(scenePhase == .active)
                    #endif
                    // Once per process: the Mac runs this task for every window it creates,
                    // and reopening the window from the Dock would repeat the startup apply and the
                    // entitlement call. iOS has one scene, so there this is normally the only claim.
                    guard LaunchOnce.startup.claim() else {
                        Self.logger.info("⟦launch-once⟧ startup work already ran in this process; skipping it for this window")
                        return
                    }
                    // Contextual tips. A test host stays unconfigured (tips off), and so does a Mac test host, which must write
                    // nothing: the reset and ledger writes of a pending "Show Tips Again" happen only once TipKit is configured.
                    #if os(iOS)
                    let tipsCarPlayConnected = CarPlayService.shared.isConnected
                    #else
                    let tipsCarPlayConnected = false
                    #endif
                    TipsCenter.shared.configureOnce(
                        settings: settingsManager,
                        mode: launchPersistence.allowsLaunchWriters ? TipsCenter.launchModeForThisProcess() : .unconfigured,
                        carPlayConnected: tipsCarPlayConnected)
                    // Must run before healAnnotationSyncCasingIfNeeded() (and
                    // before any annotation sync) — see the doc comment on
                    // migrateAnnotationIdCasingIfNeeded().
                    migrateAnnotationIdCasingIfNeeded()
                    healAnnotationSyncCasingIfNeeded()
                    // One-time: clear played flags the pre-26.9 hide primitive
                    // forged. At launch rather than lazily from the podcast screen,
                    // because the app icon badge and Home's counts read played
                    // state too — a library that only repairs when the user opens a
                    // podcast keeps lying everywhere else.
                    let repaired = podcastManager.repairForgedPlayedStateIfNeeded()
                    if repaired > 0 {
                        Self.logger.info("Hidden/played repair cleared \(repaired, privacy: .public) forged play(s) at launch")
                        await BadgeService.shared.updateBadgeCount()
                    }
                    // "Get started": answer "has this listener ever played?" once, for a library older than the played
                    // latch, then decide the card. After the repair, so a forged play can't count. The activation is here
                    // because ContentView's onboarding `onChange` never fires for someone onboarded on an earlier build,
                    // and after the check so their card first appears with "Play an episode" already decided. Not in a
                    // Mac test host, which is the developer's real app and must write nothing.
                    if launchPersistence.allowsLaunchWriters {
                        if settingsManager.hasEverPlayed == nil {
                            do {
                                let found = try await GetStartedListeningCheck.hasListening(in: modelContainer)
                                settingsManager.recordListeningCheck(found: found)
                                Self.getStartedLogger.info("⟦GETSTARTED⟧ listening check answered: found=\(found, privacy: .public)")
                            } catch {
                                Self.getStartedLogger.error("⟦GETSTARTED⟧ listening check failed; asked again next launch: \(error.localizedDescription, privacy: .public)")
                            }
                        } else {
                            Self.getStartedLogger.debug("⟦GETSTARTED⟧ listening check skipped: already answered")
                        }
                        settingsManager.activateGetStartedIfEligible()
                    }
                    // Name downloads made before download records existed. Registered
                    // on readiness: the manifest is only trustworthy once launch repair has settled. Not in a Mac
                    // test host, which is the developer's real app and must write nothing.
                    if attachesSyncProfile {
                        let queueSource = audioManager
                        let syncStore = podcastManager.syncStore
                        downloadManager.whenReady { ready in
                            let queued = queueSource.queue + (queueSource.currentItem.map { [$0] } ?? [])
                            Task {
                                await ready.backfillRecords(queueItems: queued) { guids in
                                    await syncStore.downloadRecordSeeds(forGuids: guids)
                                }
                            }
                        }
                    }
                    // Export temporaries a kill, or a late removal, left in tmp: the backstop for the export session's own cleanup.
                    // Off the main actor (it lists a directory and removes files). Not in a Mac test host, which is the developer's
                    // real app and must write nothing, and not in any XCTest host: an iOS test host shares tmp with tests that hold a
                    // live EpisodeExport-<UUID> file, and the sweep could remove it between a test's write and its read.
                    if attachesSyncProfile && !isMacUnlockTestHost {
                        Task.detached(priority: .utility) { EpisodeExportDelivery.sweepLeftovers() }
                    } else {
                        Self.logger.debug("⟦EXPORT⟧ launch sweep skipped: a test host shares its temporary directory with its tests")
                    }
                    // The apply's completion rule depends on the attached client
                    // (`completionIsServerAuthoritative`), so a launch with no client
                    // must not run it over a Pro account's persisted actions.
                    if attachesSyncProfile {
                        await performStartupSave()
                    } else {
                        Self.logger.info("⟦mac-sync⟧ test host: skipping the startup apply of persisted episode actions")
                    }
                    if attachesSyncProfile {
                        entitlementStore.startTransactionListener()
                        Task { await entitlementStore.runLaunchChecks() }
                    }
                    await refreshProEntitlementOnLaunch()
                    // After the Pro session check, never before it: the Mac Unlock refresh can wait on RevenueCat's
                    // identity transition, a fresh AppTransaction and a customer-info fetch, each to its own network
                    // timeout, and the session check (the Pro verdict, the account tier, the un-pause of a paused
                    // YourPods account) has nothing to do with Mac. The check's `identify` also leaves RevenueCat
                    // configured and settled, so this refresh finds a settled session instead of racing it.
                    #if os(macOS)
                    if !isMacUnlockTestHost {
                        await macUnlockPurchases.startIfPurchased()
                    }
                    #endif
                }
            }
        }
        // No `onChange` of the global skip distances here: it pushed the GLOBAL into the remote-command intervals and the
        // widget, replacing a playing show's own distance. `PlayerManager.startTrackingSkipIntervals`
        // re-resolves on a global change, and `AudioManager.onSkipIntervalsChanged` (wired above) updates the widget.
        // The other way back from an offline launch: the network returns while the app stays in the foreground. It
        // watches the monitor's observable value; `onConnectivityRestored` is a single slot that stream recovery owns.
        // The stops that failed while offline go out at once too, not at the next sync.
        .onChange(of: networkMonitor.isConnected) { wasConnected, isConnected in
            guard launchPersistence.allowsLaunchWriters else { return }
            guard !wasConnected, isConnected else { return }
            Task { await playerManager.drainStopOutbox() }
            guard launchSessionCheck.claimRetry() else { return }
            Self.logger.info("network restored: retrying the launch Pro session check")
            Task { await refreshProEntitlementOnLaunch() }
        }
        .onChange(of: scenePhase, initial: false) { _, newPhase in
            guard launchPersistence.allowsLaunchWriters else { return }
            Self.logger.info("⟦scene-phase⟧ phase=\(String(describing: newPhase), privacy: .public)")
            // Ultra's polling follows the scene on iOS: `.active` asks at once, `.background` cancels the scheduler's
            // task, `.inactive` changes nothing. First in the handler, so the scheduler is backgrounded before a sync is
            // cancelled below (the cancelled pipeline's `defer` kicks it). Never on the Mac: `scenePhase` is per window there,
            // and `MacUltraPolling` feeds the same flag from the app delegate.
            #if os(iOS)
            switch newPhase {
            case .active: ultraStore.scheduler.setForeground(true)
            case .background: ultraStore.scheduler.setForeground(false)
            default: break
            }
            #endif
            if newPhase == .active {
                #if os(iOS)
                macTranscriptComposition.sceneDidBecomeActive()
                #endif
                autoSleepCoordinator.applicationDidBecomeActive()
                // The vendor identifier is nil before first unlock; re-read it.
                InstallIdentity.recordDeviceFacts()
                downloadManager.retryInitialization()
                // Saved lists a launch before first unlock could not read are read now (a sync pass also retries first).
                if let savedLists = playerManager.savedListEngine?.library, !savedLists.isLoaded {
                    Task { await savedLists.load() }
                }
                // A launch session check that failed (an offline cold launch) is retried now, at most
                // `LaunchSessionCheckRetry.maxRetries` times and never alongside another attempt.
                if launchSessionCheck.claimRetry() {
                    Self.logger.info("scenePhase .active: retrying the launch Pro session check")
                    Task { await refreshProEntitlementOnLaunch() }
                }
                // While an Ultra purchase is being confirmed, a return to the foreground asks the server once. Once
                // per foreground, not a playback hot path. The model sends nothing unless a check is owed: a purchase is waiting, a failed
                // purchase left one check, or RevenueCat shows a purchase the server has not confirmed (then at most once a minute).
                Task { await ultraOfferModel.appBecameActive() }
                // A purge made on another device is heard here too, at most once per 10 minutes.
                ultraPurgeRecheck.appBecameActive()
                // What's New and News, at most once a day per file and only while the gate is open.
                // Here only: never at launch, from background refresh or from a sync.
                announcementStore.appBecameActive()
                #if os(iOS)
                // A first-launch stamp that launch deferred (defaults unreadable) runs now, before the
                // foreground sync asks the gate. Stamping re-applies the gate, which resumes a paused profile.
                entitlementStore.retryDeferredFirstLaunch(
                    isReadable: { StoreHealthProbe.storeIsReadable(storeURL: Self.modelStoreURL()) },
                    hasSyncProfile: { ServerProfile.loadSaved().contains { !$0.isLocal } })
                #endif
                // Detect if the binary was replaced while the app was suspended
                // (e.g. TestFlight update). If so, force a full view tree rebuild.
                let lastBuild = UserDefaults.standard.string(forKey: Self.lastBuildKey) ?? ""
                if Self.currentBuild != lastBuild {
                    UserDefaults.standard.set(Self.currentBuild, forKey: Self.lastBuildKey)
                    viewTreeId = UUID()
                }
                
                // Run time-based download cleanup (after 1 week / 1 month policies).
                // Resolve overrides only for the guids cleanup will
                // actually consult (`playedDates.keys`) instead of walking every
                // episode of every override podcast on every foreground.
                let globalPolicy = settingsManager.defaultDownloadCleanupPolicy
                let podcastPolicies = podcastManager.downloadCleanupPolicyOverrides(
                    forGuids: Array(downloadManager.playedDates.keys)
                )
                downloadManager.cleanupExpiredDownloads(
                    globalPolicy: globalPolicy,
                    podcastPolicies: podcastPolicies
                )
                // Not in a Mac test host, which is the developer's real app: the eviction deletes files.
                if attachesSyncProfile {
                    downloadManager.enforceStorageLimit()
                }
                // A protected-feed download held for Wi-Fi starts when the app comes back on Wi-Fi, and a failed
                // Up Next restore is retried.
                ForegroundUpkeep.run(
                    queueRestorationFailed: { audioManager.queueRestorationState == .failed },
                    retryQueueRestoration: { Task { try? await audioManager.retryQueueRestoration() } },
                    resumeProtectedDownloads: { downloadManager.resumePendingProtectedDownloads() })
                
                // Duration-based auto-hide: run on every foreground so the list
                // freshens even without a full sync cycle (a YourPods profile waits for its sync's queue pull).
                Task { @MainActor in
                    await podcastManager.autoHideOnForeground(
                        settingsManager: settingsManager,
                        downloadManager: downloadManager
                    )
                }
                
                // Foreground sync: refresh feeds + sync subscriptions/episode actions/queue
                // from server. Debounced to avoid spamming on rapid foreground/background cycles.
                #if os(iOS)
                let bgService = BackgroundRefreshService.shared
                let platform = SyncPlatform.current
                let action = bgService.foregroundAction(platform: platform)
                Self.logger.info("scenePhase .active: platform=\(String(describing: platform), privacy: .public) action=\(String(describing: action), privacy: .public)")
                switch action {
                case .fullSync:
                    foregroundSyncRun?.cancel()
                    foregroundSyncRun = LifecycleBackgroundRun.start(
                        name: "foreground-sync", acquire: LifecycleBackgroundRun.acquireSystemAssertion
                    ) {
                        await bgService.performForegroundSync()
                    }
                case .nowPlayingPull:
                    // Mac window refocus inside the full-sync debounce: pull only the
                    // server's now-playing so an iPhone → Mac switch still lands at
                    // once (see SyncLifecyclePolicy.foregroundSyncDebounceInterval).
                    bgService.lastNowPlayingRefocusPullDate = Date()
                    Self.logger.info("scenePhase .active: Mac refocus inside the full-sync debounce — pulling now-playing only")
                    Task { await playerManager.reconcileNowPlayingWithServer() }
                case .warmOpenPull(let playedState, let nowPlaying):
                    // iPhone/iPad warm open inside the full-sync debounce: the played-state
                    // pull, so an episode finished elsewhere leaves Up Next now, then the
                    // now-playing reconcile, so a place another device moved to is picked up
                    // (SyncLifecyclePolicy.shouldPerformPlayedStatePull and
                    // shouldPerformWarmOpenNowPlayingPull, each on its own interval).
                    Self.logger.info("scenePhase .active: warm open inside the full-sync debounce — playedState=\(playedState, privacy: .public) nowPlaying=\(nowPlaying, privacy: .public)")
                    foregroundSyncRun?.cancel()
                    foregroundSyncRun = LifecycleBackgroundRun.start(
                        name: "warm-open-pull", acquire: LifecycleBackgroundRun.acquireSystemAssertion
                    ) {
                        let pull = bgService.startWarmOpenPull(playedState: playedState, nowPlaying: nowPlaying)
                        await withTaskCancellationHandler {
                            await pull.value
                        } onCancel: {
                            pull.cancel()
                        }
                    }
                case .none:
                    break
                }
                
                // Recalculate badge count on foreground — reflects episodes played
                // since last open and any new episodes from background sync.
                Task {
                    await BadgeService.shared.updateBadgeCount()
                }
                #endif
            }
            if newPhase == .background {
                #if os(iOS)
                macTranscriptComposition.sceneDidEnterBackground()
                #endif
                // On a real iOS device, .background is the last beat before
                // suspension: a SQLite write that straddles suspension is killed
                // with 0xDEAD10CC, and a heavy SwiftData save (applyEpisodeActions)
                // that blocks the 5s termination watchdog is killed with 0x8BADF00D.
                // So in-flight sync MUST be cancelled here.
                //
                // The iOS-app-on-Mac receives .background whenever its window loses
                // key focus (e.g. the user switching to the browser to confirm a
                // sync landed). macOS never suspension-kills for a held lock, and the
                // playback reconcile is a LATE sync step — cancelling it there means
                // the Mac never adopts server now-playing/queue ("Mac stays stale").
                // Skip the cancel on Mac so the in-flight sync runs to completion.
                // The native Mac app is never suspended at all, so it never cancels either.
                let platform = SyncPlatform.current
                let cancelInFlightSync = SyncLifecyclePolicy.cancelsInFlightSyncOnBackground(platform: platform)
                Self.logger.info("scenePhase .background: platform=\(String(describing: platform), privacy: .public) cancelInFlightSync=\(cancelInFlightSync, privacy: .public)")
                if cancelInFlightSync {
                    // The purge re-check's answer may clear device state: never after suspension starts.
                    ultraPurgeRecheck.appWentToBackground()
                    announcementStore.appWentToBackground()
                    #if os(iOS)
                    foregroundSyncRun?.cancel()
                    foregroundSyncRun = nil
                    #endif

                    // Also stop the SHARED sync pipeline and the login/playback
                    // sync: view-initiated syncs (pull-to-refresh, Home buttons)
                    // and setSyncClient's initial sync run in tasks no other
                    // lifecycle hook can reach — without these cancels they keep
                    // opening SQLite write transactions in the background.
                    podcastManager.cancelActiveSync()
                    playerManager.cancelInFlightPlaybackSync()
                }

                // Acquire before local saves; the async flush runs only with an owned assertion.
                #if os(iOS)
                backgroundSaveRun?.cancel()
                backgroundSaveRun = LifecycleBackgroundRun.start(
                    name: "bg-save", acquire: LifecycleBackgroundRun.acquireSystemAssertion
                ) {
                    await LifecycleSaves.pushPendingState(player: playerManager, podcast: podcastManager)
                }
                #endif

                // Synchronous saves — must complete before suspension
                LifecycleSaves.saveLocalState(player: playerManager, audio: audioManager, podcast: podcastManager)

                // Diagnostic: emit the write/assertion/overlap delta at the
                // last reliable beat before suspension. No-op unless enabled.
                // iOS-only: instrumentationFileSizes() is itself declared under
                // #if os(iOS), so an unguarded call here breaks the macOS build.
                #if os(iOS)
                WriteInstrumentation.shared.emitReport(
                    reason: "background",
                    fileSizes: Self.instrumentationFileSizes()
                )
                #endif
                
                // Re-schedule background refresh — Apple recommends scheduling
                // every time the app enters background for maximum reliability.
                BackgroundRefreshService.shared.scheduleRefresh()
                
                #if !os(iOS)
                Task {
                    await LifecycleSaves.pushPendingState(player: playerManager, podcast: podcastManager)
                }
                #endif
            }
        }
        #if os(macOS)
        // A helper cold launch must neither create nor restore a visible window.
        .defaultLaunchBehavior(isMacAgentBackgroundLaunch ? .suppressed : .automatic)
        .restorationBehavior(isMacAgentBackgroundLaunch ? .disabled : .automatic)
        // One main window: a deep link goes to it, and its size has a floor.
        .defaultSize(width: 1100, height: 720)
        .windowResizability(.contentMinSize)
        .handlesExternalEvents(matching: ["*"])
        .commands {
            if launchPersistence.allowsLaunchWriters {
                MacCommands(player: playerManager, podcast: podcastManager, settings: settingsManager,
                            downloads: downloadManager, sleepTimer: sleepTimerManager,
                            navigation: navigationState, requests: MacMenuRequests.shared)
            }
        }
        #endif

        #if os(macOS)
        // The Mac's Settings window (⌘,). A scene inherits nothing from another, so it
        // repeats the main window's environment line for line (`SceneEnvironmentParityTests`).
        Settings {
            if launchPersistence.isMacTestHost {
                EmptyView()
            } else {
                MacSettingsWindow()
                    .environment(macAgentConnections)
                    .task { await macTranscriptComposition.bootstrapIfNeeded() }
                    .environment(macMenuBarLifecycle)
                    .macUnlockSheet(context: .settingsWindow, presenter: macUnlockPresenter, purchases: macUnlockPurchases, entitlements: entitlementStore)
                    .environment(audioManager)
                    .environment(settingsManager)
                    .environment(playerManager)
                    .environment(podcastManager)
                    .environment(navigationState)
                    .environment(sleepTimerManager)
                    .environment(downloadManager)
                    .environment(networkMonitor)
                    .environment(subscriptionManager)
                    .environment(entitlementStore)
                    .environment(ultraOfferModel)
                    .environment(macFeatureGate)
                    .environment(macUnlockPresenter)
                    .environment(chapterCoordinator)
                    .environment(\.transcriptPresentation, transcriptPresentation)
                    .environment(\.transcriptGenerator, transcriptPresentation?.transcriptGenerator)
                    .environment(\.transcriptTools, macTranscriptTools)
                    .environment(\.macUnlockSheetHost, MacUnlockSheetHost(presenter: macUnlockPresenter, purchases: macUnlockPurchases, entitlements: entitlementStore))
                    .environment(\.episodeDragStore, episodeDragStore)
                    .environment(\.podcastImporter, podcastImporter)
                    .environment(\.glassAppearance, settingsManager.glassAppearance)
                    .environment(\.ultraStore, ultraStore)
                    .environment(\.ultraRun, ultraRun)
                    .environment(\.savedListLibrary, playerManager.savedListEngine?.library)
                    .environment(\.announcementStore, announcementStore)
                    .modelContainer(modelContainer)
                    .preferredColorScheme(settingsManager.appearance.colorScheme)
            }
        }

        Window("Transcript Search", id: "transcript-search") {
            if launchPersistence.isMacTestHost {
                EmptyView()
            } else {
                TranscriptLibrarySearchView(composition: macTranscriptComposition,
                    sourceMetadata: downloadManager.sourceMetadataStore,
                    episodeResolver: macTranscriptComposition.episodeResolver,
                    checkedSources: verifiedLocalAudioSources)
                    .environment(audioManager)
                    .environment(playerManager)
                    .environment(downloadManager)
                    .environment(macFeatureGate)
                    .environment(macUnlockPresenter)
                    .environment(\.transcriptTools, macSearchTranscriptTools)
                    .macUnlockSheet(context: .transcriptSearchWindow, presenter: macUnlockPresenter, purchases: macUnlockPurchases, entitlements: entitlementStore)
                    .environment(\.ultraStore, ultraStore)
                    .environment(\.savedListLibrary, playerManager.savedListEngine?.library)
                    .preferredColorScheme(settingsManager.appearance.colorScheme)
            }
        }
        .restorationBehavior(isMacAgentBackgroundLaunch ? .disabled : .automatic)
        .defaultSize(width: 980, height: 660)
        .windowResizability(.contentMinSize)

        Window(Text(String(localized: "captions.title", defaultValue: "Live Captions")), id: "live-captions") {
            if launchPersistence.isMacTestHost {
                EmptyView()
            } else {
                LiveCaptionsWindow(composition: macTranscriptComposition)
                    .environment(audioManager)
                    .environment(playerManager)
                    .environment(downloadManager)
                    .environment(macFeatureGate)
                    .environment(macUnlockPresenter)
                    .environment(\.transcriptPresentation, transcriptPresentation)
                    .environment(\.transcriptGenerator, transcriptPresentation?.transcriptGenerator)
                    .environment(\.transcriptTools, macCaptionsTranscriptTools)
                    .macUnlockSheet(context: .liveCaptionsWindow, presenter: macUnlockPresenter, purchases: macUnlockPurchases, entitlements: entitlementStore)
                    .environment(\.ultraStore, ultraStore)
                    .environment(\.savedListLibrary, playerManager.savedListEngine?.library)
                    .preferredColorScheme(settingsManager.appearance.colorScheme)
            }
        }
        .restorationBehavior(isMacAgentBackgroundLaunch ? .disabled : .automatic)
        .defaultSize(width: 640, height: 240)
        .windowResizability(.contentMinSize)
        .windowLevel(.floating)
        #endif
    }
    
    // MARK: - Deferred Startup Save
    
    /// Applies episode actions from the persisted action map, protected by a
    /// background task assertion to prevent `0xDEAD10CC` kills.
    ///
    /// **Why deferred:** `applyEpisodeActions()` calls `modelContext.save()`
    /// per-podcast (to avoid __CFStringEqual crashes), which takes ~11 seconds
    /// for large libraries. When this ran in `App.init()`, the system would
    /// suspend the app while it held an active SQLite write lock, triggering
    /// a `0xDEAD10CC` watchdog kill. The sentinel was never cleared, causing
    /// store deletion and a blank library on next launch.
    ///
    /// **Fix:** `beginBackgroundTask` gives up to 30 seconds of execution time
    /// even when the device is locked. If the system's expiration handler fires,
    /// we end cleanly and let the sentinel trigger recovery on next launch.
    /// One-time heal for the annotation snake_case→camelCase push regression.
    ///
    /// During the broken window, pushes returned `200 {synced:0}` (the server
    /// dropped every snake_case item), so iOS marked notes clean that never
    /// reached the server, and deletes never propagated. Re-dirty all local
    /// annotations so the next sync re-pushes them, and reset the pull cursor so
    /// the full-state push response re-imports any server notes that were locally
    /// hard-deleted. Runs in the deferred `.task` — never `init` — to avoid a
    /// SwiftData write while the store may be straddling suspension (0xDEAD10CC).
    @MainActor
    private func healAnnotationSyncCasingIfNeeded() {
        Self.healAnnotationSyncCasingIfNeeded(settings: settingsManager, annotationService: podcastManager.annotationService)
    }

    /// The heal's body, with its two dependencies passed in. Visible to tests via `@testable import`.
    @MainActor
    static func healAnnotationSyncCasingIfNeeded(settings: SettingsManager, annotationService: AnnotationService?) {
        guard !settings.didHealAnnotationSyncCasing else { return }
        let redirtied = annotationService?.markAllDirtyForResync() ?? 0
        settings.clearAnnotationCursors()
        settings.didHealAnnotationSyncCasing = true
        logger.info("Annotation sync-casing heal: re-dirtied \(redirtied) annotations, reset pull cursor")
    }

    /// One-time migration for the annotation ID-casing bug —
    /// unrelated to `healAnnotationSyncCasingIfNeeded()` above, which
    /// heals a JSON key-casing regression, not this UUID-string-casing one.
    ///
    /// iOS used to mint `UUID().uuidString` (uppercase); the server
    /// canonicalizes every id to lowercase and `fetchAnnotation`'s lookup now
    /// lowercases too, so a row still carrying its pre-fix uppercase id would
    /// never be found by a server round-trip and would duplicate. Lowercasing
    /// every stored id (and merging any pair that collides post-lowercase,
    /// keeping the newer `updatedAt`) makes those lookups match.
    ///
    /// MUST run before this launch's first annotation sync — same suspension
    /// rationale as the heal above, hence the deferred `.task` rather than
    /// `init`. Runs before `healAnnotationSyncCasingIfNeeded()` in that task:
    /// order between the two heals doesn't matter to either one individually,
    /// but this one must land before ANY annotation sync, and putting it
    /// first removes any doubt.
    @MainActor
    private func migrateAnnotationIdCasingIfNeeded() {
        guard !settingsManager.didMigrateAnnotationIdCasing else { return }
        let result = podcastManager.annotationService?.migrateAnnotationIdCasing() ?? (migrated: 0, merged: 0)
        settingsManager.didMigrateAnnotationIdCasing = true
        Self.logger.info("Annotation id-casing migration: lowercased \(result.migrated), merged \(result.merged) collision(s)")
    }

    /// The live `UltraOfferModel.Dependencies`: the one place the build channel, the Ultra-account rule and
    /// the purchase-recording rule enter the model. Every closure reads its service when it is called, so a profile switch re-points it,
    /// and holds the service weakly, because the app holds them. The Ultra account is the resolver's: the active
    /// YourPods profile, or a saved one used for Ultra only. The resolver holds nothing of the model, so holding it strongly makes no
    /// cycle. It reaches no singleton: the resolver and the signed-in Firebase uid are passed in, so `UltraOfferWiringTests` runs these
    /// closures over test fakes.
    static func ultraOfferDependencies(settings: SettingsManager, subscriptions: SubscriptionManager, entitlements: EntitlementStore,
                                       ultraAccounts: UltraAccountResolver,
                                       currentFirebaseUID: @escaping @MainActor () -> String?) -> UltraOfferModel.Dependencies {
        #if os(macOS)
        let isMac = true
        #else
        let isMac = false
        #endif
        return UltraOfferModel.Dependencies(
            offerAPI: { ultraAccounts.accountAPI() },
            sessionAPI: { ultraAccounts.accountAPI() },
            // The Firebase uid RevenueCat buys for, and only while there is an Ultra account: the active YourPods profile, or in
            // Ultra-only mode the saved one. Vault or gPodder active with the mode absent is no account (guard 5).
            // In Ultra-only mode the signed-in Firebase user must be that account (`needsSignIn` false): otherwise the uid is someone
            // else's, and nothing could confirm a purchase made for it. With the mode absent `needsSignIn` is false, as today.
            activeAccountID: {
                guard ultraAccounts.account != nil, !ultraAccounts.needsSignIn else { return nil }
                return currentFirebaseUID()
            },
            sessionSaysUltra: { [weak subscriptions] in subscriptions?.ultraAdvisory ?? false },
            // Shows "being confirmed" and prompts a session check; never Ultra itself (only `sessionSaysUltra` is the server's answer).
            rcHasUltraEntitlement: { [weak subscriptions] in subscriptions?.rcHasUltraEntitlement ?? false },
            channel: { [weak entitlements] in entitlements?.channel ?? .unknown },
            storefrontCountryCode: { [weak entitlements] in await entitlements?.appStore.storefrontCountryCode() },
            ultraDisplayPrice: { [weak subscriptions] in subscriptions?.ultraDisplayPrice },
            ultraYearlyPrice: { [weak subscriptions] in subscriptions?.ultraYearlyPrice },
            retryOfferingIfMissing: { [weak subscriptions] in await subscriptions?.retryUltraOfferingIfMissing() },
            // The plan the model chose (`planToBuy`): yearly only while the server and the store both offer it.
            purchase: { [weak subscriptions] plan in await subscriptions?.purchaseUltra(plan: plan) ?? .unavailable },
            restore: { [weak subscriptions] in await subscriptions?.restoreUltra() ?? .unavailable },
            // Recorded as `ProPaywallView.subscribe` records a Pro purchase (the Ultra product also carries RevenueCat's `pro`), but
            // under the Ultra account's email, which is the active profile's username unless Ultra-only mode is in effect: then a gPodder
            // or Vault profile syncs and its login is not the account that bought. `EntitlementStore` keys its purchase window by that
            // email, not by the uid the model passes; the model has just checked the buying account is still the Ultra account. A paused
            // account then resumes and its sync waits for the server (`onSyncAccessChanged`), so it never meets `403 account pending`.
            recordPurchase: { [weak entitlements] _ in
                guard let entitlements, let account = ultraAccounts.account?.email else {
                    Logger(subsystem: "com.yourpods", category: "ultra")
                        .error("⟦ULTRA⟧ bought Ultra but there is no Ultra account to record it for")
                    return
                }
                entitlements.recordPurchasedPro(account: account)
            },
            applySession: { [weak subscriptions] in subscriptions?.applyServerSession($0) },
            sleep: { try await Task.sleep(for: $0) },
            now: { Date() },
            isMac: isMac)
    }

    /// Refresh the Pro entitlement on launch for a returning YourPods Pro user.
    ///
    /// Sign-in sets `isPro` directly, but `SubscriptionManager` is recreated each
    /// launch, so without this a returning Pro user would see the upgrade nudge again.
    /// The server is the source of truth; if the call fails (offline/auth not ready)
    /// we never crash on launch, and the next foreground tries again (`launchSessionCheck`).
    ///
    /// A YourPods account the Sync Unlock gate has paused has no wired client, but it still
    /// gets this session check, through a client built only for the check and never wired.
    /// The tier it reports reaches `EntitlementStore` through `onAccountTier`,
    /// which is how a paused account learns it was unlocked.
    ///
    /// An Ultra-only account gets its own check, through its facade: the session and RevenueCat, never a
    /// Sync Unlock proof (`launchSessionTarget`, `runUltraOnlySessionCheck`).
    private func refreshProEntitlementOnLaunch() async {
        let proClient: YourPodsProClient
        switch Self.launchSessionTarget(wired: podcastManager.currentSyncClient, attachesSyncProfile: attachesSyncProfile,
                                        isSyncPaused: podcastManager.isSyncPaused, activeProfile: settingsManager.activeProfile,
                                        ultraAccounts: ultraAccounts) {
        case .wired(let wired):
            proClient = wired
        case .paused(let sessionOnly):
            // A paused account: a session check only, never wired. Dormant until the
            // server's go-free switch D, because before D the server never answers "pending" to the app.
            Self.logger.info("⟦unlock⟧ paused YourPods account: session check only")
            proClient = sessionOnly
        case .ultraOnly(let api):
            // The Ultra-only account: its session and RevenueCat, never a Sync Unlock proof.
            launchSessionCheck.begin()
            do {
                try await Self.runUltraOnlySessionCheck(api: api, subscriptions: subscriptionManager)
                launchSessionCheck.finish(succeeded: true)
            } catch {
                Self.logger.error("Launch Ultra-only session check failed: \(error.localizedDescription)")
                launchSessionCheck.finish(succeeded: false)
            }
            return
        case nil:
            launchSessionCheck.finish(succeeded: true)   // nothing to check: arms no retry
            return
        }
        launchSessionCheck.begin()
        do {
            let session = try await proClient.validateSession()
            subscriptionManager.applyServerSession(session)
            // Re-identify to RevenueCat on launch so a returning user's entitlement and
            // offerings load against their Firebase UID (SubscriptionManager is recreated
            // each launch). Never anonymous.
            if let uid = session.user.firebaseUid {
                subscriptionManager.identify(
                    firebaseUID: uid,
                    earlyAdopterPricingEligible: session.earlyAdopterPricingEligible ?? false)
            }
            // A pending account that this device can prove a purchase for gets the proof now, and a
            // TestFlight build renews its sandbox unlock. A failure changes nothing: the next launch tries again.
            // After the RevenueCat setup above, so a slow request cannot delay Pro offerings and entitlements.
            _ = await entitlementStore.sendProofIfNeeded(
                account: session.user.email, tier: session.accountTier,
                submit: { try await proClient.submitSyncUnlockProof($0) })
            launchSessionCheck.finish(succeeded: true)
        } catch {
            // Armed for the next foreground (see the `.active` branch): `serverIsPro` defaults to false in a
            // `SubscriptionManager` recreated every launch, so one offline cold launch would otherwise leave a
            // paying user shown the upgrade prompt, with Subscribe and Restore refusing to run, until the next one.
            Self.logger.error("Launch Pro entitlement refresh failed: \(error.localizedDescription)")
            launchSessionCheck.finish(succeeded: false)
        }
    }

    private func performStartupSave() async {
        // Guard: only apply if there are actions to process
        guard !podcastManager.actionMap.isEmpty else { return }
        
        isApplyingStartupActions = true
        defer { isApplyingStartupActions = false }
        
        // Run the apply in a child task so the expiration handler can stop it.
        // Ending the assertion WITHOUT cancelling the apply leaves the save
        // loop writing unprotected — iOS suspends mid-commit → 0xDEAD10CC.
        // (Created before the assertion, but on the MainActor it cannot start
        // until the next suspension point, after beginBackgroundTask returns.)
        let applyTask = Task { [podcastManager, settingsManager] in
            await podcastManager.applyEpisodeActionsAsync(
                strategy: settingsManager.syncConflictStrategy
            )
        }

        #if os(iOS)
        var bgTaskId: UIBackgroundTaskIdentifier = .invalid
        if NSClassFromString("XCTestCase") == nil {
            bgTaskId = UIApplication.shared.beginBackgroundTask(withName: "startup-save") {
                // Expiration handler — system is about to suspend us.
                // Cancel the apply loop (its per-batch cancellation gates stop
                // further writes), then end the task cleanly.
                Self.logger.warning("Background task expired during startup save — cancelling apply")
                applyTask.cancel()
                UIApplication.shared.endBackgroundTask(bgTaskId)
                bgTaskId = .invalid
            }
        }
        #endif

        // NOTE: Sentinel removed from performStartupSave.
        // Previously, a sentinel was set before the save and cleared after.
        // If the app was killed mid-save (e.g. by the watchdog), the sentinel
        // caused the ENTIRE store to be deleted on next launch — blank library.
        // A mid-save kill only means some positions aren't applied yet;
        // the next sync corrects this. Store deletion is overkill.
        // The sentinel is retained in StoreHealthProbe for init-time corruption.

        _ = await applyTask.value
        
        #if os(iOS)
        if bgTaskId != .invalid {
            UIApplication.shared.endBackgroundTask(bgTaskId)
        }
        #endif
        
        Self.logger.info("Deferred startup save completed successfully")
    }
    
    /// A subtle loading overlay shown while episode positions are being applied.
    @ViewBuilder
    private var startupLoadingOverlay: some View {
        VStack(spacing: 12) {
            ProgressView()
                .controlSize(.regular)
            Text("Syncing positions…")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
        .padding(24)
        .yourPodsGlass(role: .overlay, cornerRadius: 16)
        .motionTransition(.opacity.combined(with: .scale(scale: 0.9)))
        .animation(.easeInOut(duration: 0.3), value: true)
    }
    
    // MARK: - Store Recovery
    
    /// Resolve the actual ModelContainer store path.
    ///
    /// SwiftData places `default.store` in the app group shared container
    /// when the app has an app group entitlement. The standard
    /// `applicationSupportDirectory` is the *non-shared* container and
    /// does NOT contain the store.
    ///
    /// Visible to tests via `@testable import`.
    nonisolated static func modelStoreURL() -> URL {
        resolvedStoreURL
    }

    /// Resolved, and its directory created, once per process: `modelStoreURL()` is on the guarded-save path.
    nonisolated private static let resolvedStoreURL: URL = {
        // SwiftData places default.store in the app group shared container
        // when the app has a group entitlement. We must resolve via
        // containerURL(forSecurityApplicationGroupIdentifier:) to find it.
        if let groupURL = FileManager.default.containerURL(
            forSecurityApplicationGroupIdentifier: "group.com.asecretcompany.yourpods"
        ) {
            let storeDir = groupURL
                .appendingPathComponent("Library")
                .appendingPathComponent("Application Support")
            // Ensure the directory exists — first launch or fresh simulator
            // may not have Library/Application Support/ yet, causing
            // "Sandbox access to file-write-create denied" errors.
            try? FileManager.default.createDirectory(
                at: storeDir,
                withIntermediateDirectories: true
            )
            return storeDir.appendingPathComponent("default.store")
        }
        // Fallback: standard Application Support (tests without entitlement, etc.)
        return URL.applicationSupportDirectory.appendingPathComponent("default.store")
    }()
    
    /// Set the SwiftData store and its WAL/SHM files aside as `<store>.corrupt-<ms>{,-wal,-shm}`, so launch can
    /// recreate the store while the bytes stay recoverable. Keeps the first set ever set aside, which
    /// is the real library when a rebuilt store fails again on later launches, plus the two newest. A file that
    /// can't be moved is deleted, so recovery is never worse than a delete. Runs inside `App.init`, before any
    /// container exists: never reads `UIApplication`.
    ///
    /// Visible to tests via `@testable import`.
    static func setStoreAside(storeURL: URL, now: Date = Date()) {
        let fileManager = FileManager.default
        let suffixes = ["", "-wal", "-shm"]
        let asidePrefix = storeURL.lastPathComponent + ".corrupt-"
        func aside(_ stamp: Int64, _ suffix: String) -> URL {
            URL(fileURLWithPath: storeURL.path + ".corrupt-\(stamp)" + suffix)
        }
        let directory = storeURL.deletingLastPathComponent()
        func setsByStamp() -> [Int64: [String]] {
            let names = (try? fileManager.contentsOfDirectory(atPath: directory.path)) ?? []
            var sets: [Int64: [String]] = [:]
            for name in names where name.hasPrefix(asidePrefix) {
                var rest = name.dropFirst(asidePrefix.count)
                for suffix in ["-wal", "-shm"] where rest.hasSuffix(suffix) { rest = rest.dropLast(suffix.count) }
                guard let setStamp = Int64(rest) else { continue }
                sets[setStamp, default: []].append(name)
            }
            return sets
        }
        // Stamps only increase, so their order is the order the sets were made in, even after the clock went back
        // or when a preflight move and a container-failure move land in the same millisecond.
        let clock = Int64((now.timeIntervalSince1970 * 1000).rounded(.down))
        let stamp = max(clock, (setsByStamp().keys.max() ?? Int64.min) + 1)

        for suffix in suffixes {
            let fileURL = URL(fileURLWithPath: storeURL.path + suffix)
            guard fileManager.fileExists(atPath: fileURL.path) else { continue }
            do {
                try fileManager.moveItem(at: fileURL, to: aside(stamp, suffix))
            } catch {
                logger.fault("⟦store-open⟧ could not set \(fileURL.lastPathComponent, privacy: .public) aside, deleting it: \(String(describing: error), privacy: .public)")
                try? fileManager.removeItem(at: fileURL)
            }
        }
        logger.warning("⟦store-open⟧ store set aside as \(asidePrefix, privacy: .public)\(stamp)")

        // Keep the first set and the two newest; prune the ones in between.
        let sets = setsByStamp()
        let ordered = sets.keys.sorted()
        for oldStamp in ordered.dropFirst().dropLast(2) {
            for name in sets[oldStamp] ?? [] {
                try? fileManager.removeItem(at: directory.appendingPathComponent(name))
            }
        }
    }

    /// Clear sync-related UserDefaults state after store corruption recovery.
    /// Called alongside setStoreAside(storeURL:) so that the rebuilt store gets a
    /// clean sync from the server without stale actionMap conflicts.
    ///
    /// Visible to tests via `@testable import`.
    static func clearSyncStateForStoreRecovery() {
        let defaults = UserDefaults.standard
        
        // Clear episode action map — stale positions from before corruption
        // would cause a flood of sync conflicts against server data
        defaults.removeObject(forKey: "episodeActionMap")
        // Also clear the file-based action maps + completion outboxes (global and
        // every profile-scoped variant) — stale positions from any profile would
        // otherwise flood sync with conflicts after store recovery.
        let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
        if let appSupport,
           let files = try? FileManager.default.contentsOfDirectory(at: appSupport, includingPropertiesForKeys: nil) {
            for url in files {
                let name = url.lastPathComponent
                if name.hasPrefix("episodeActionMap") || name.hasPrefix("pendingCompletionOutbox") {
                    try? FileManager.default.removeItem(at: url)
                }
            }
        }

        // Clear conflict counts — they're meaningless after store deletion
        defaults.removeObject(forKey: "syncConflictCounts")

        // The notes the server refused for the account's episode limit, for every profile. The `Annotation` rows they name are
        // gone: a surviving park would show "Some notes aren't syncing" over nothing, and hold back a new note on a parked
        // episode until some delete released it. One blob for every profile; removed, never zeroed.
        defaults.removeObject(forKey: NotesLimitParking.defaultsKey)

        // The notes cursors, every profile's and the retired global one. The `Annotation` rows are gone with the store; a
        // surviving cursor makes the next pull a delta from it, and nothing re-delivers the older notes. Removed, the next pull
        // is a full one.
        SettingsManager.removeAnnotationCursors(from: defaults)
        
        // Reset sync timestamps and clear subscription URLs for all profiles.
        // We iterate UserDefaults keys because we don't know which profile(s) exist.
        // Clearing subscriptionUrls ensures loadSubscriptions() starts fresh
        // instead of filtering against stale URLs that reference deleted Podcast objects.
        // The pending fetches go too: the reset timestamps make the next sync a full pull, which lists every show again.
        let allKeys = defaults.dictionaryRepresentation().keys
        for key in allKeys {
            // Which folder each show was in on the server. The `Podcast` rows are gone, so every `groupId` reads nil again
            // while this still names the old folders: left in place, the next merge reads each show as ungrouped here and
            // pushes the removals. Removed, the server's folders come back as a first merge. Starter markers also
            // refer to the deleted rows. Remove these keys rather than replacing them with empty values.
            if key.hasPrefix("groupAssignmentsBase_") || key.hasPrefix("groupAssignmentsDeliberatelyEmptied_") ||
               key.hasPrefix("groupAssignmentsDeletedGroups_") || key.hasPrefix("automaticGroupAssignments_") {
                defaults.removeObject(forKey: key)
                continue
            }
            // The per-podcast settings delta cursor: the rebuilt library has applied none of what it covers, so a surviving
            // cursor would pull a delta of settings this store has never seen. Removed, never zeroed.
            if key.hasPrefix("podcastSettingsCursor_") {
                defaults.removeObject(forKey: key)
                continue
            }
            // What each wire profile's server document last accepted per show. The overrides themselves live on the deleted
            // `Podcast` rows, so a surviving base reads every rebuilt show as "cleared all it had": the push runs before the
            // pull and sends a `null` per key, which on `PATCH /settings/profile/podcasts` deletes the web's overrides.
            // The promotions counter goes with it, so a re-recorded base is cleaned of old echoes again. The prefixes do not
            // overlap (`Base_` vs `BaseP`). Removed, never zeroed.
            if key.hasPrefix("proPodcastSettingsBase_") || key.hasPrefix("proPodcastSettingsBasePromotions_") {
                defaults.removeObject(forKey: key)
                continue
            }
            // The Pro `/playback/recent` delta cursor (`lastEpisodeActionSyncToken_<profile>`; the `lastEpisodeActionSync_`
            // prefix below does not match it). On Pro, played state arrives only through that delta and the server never
            // re-serves rows before an echoed cursor, so a surviving one leaves the rebuilt library unplayed for good.
            // Removed, never zeroed: a nil token is what requests the full pull.
            if key.hasPrefix(EpisodeActionSyncService.cursorTokenKeyPrefix) {
                defaults.removeObject(forKey: key)
                continue
            }
            if key.hasPrefix("lastSubscriptionSync_") ||
               key.hasPrefix("lastEpisodeActionSync_") ||
               key.hasPrefix("subscriptionUrls_") ||
               key.hasPrefix("pendingSubscriptionFetches_") {
                if key.hasPrefix("subscriptionUrls_") || key.hasPrefix("pendingSubscriptionFetches_") {
                    defaults.removeObject(forKey: key)
                } else {
                    defaults.set(0, forKey: key)
                }
            }
        }
        
        logger.info("Cleared sync state for store recovery (actionMap, conflicts, notes limit park, notes cursor, timestamps, subscription URLs, pending fetches, group assignment bases, settings cursors, settings bases)")
    }
}

// MARK: - The launch session check's account

extension YourPodsApp {
    /// The account the launch session check asks our server about (`POST /auth/session`).
    enum LaunchSessionTarget {
        /// The wired YourPods client: today's check.
        case wired(YourPodsProClient)
        /// A client built for the check of a YourPods profile the Sync Unlock gate has paused, never wired.
        case paused(YourPodsProClient)
        /// The Ultra-only account's facade, as `UltraAccountResolver.sessionAPI()` hands it out.
        case ultraOnly(any YourPodsAccountAPI)
    }

    /// Which account the launch session check asks, or nil when there is none.
    ///
    /// In order: the wired YourPods client; a client built for the check of the active YourPods profile the Sync Unlock gate has
    /// paused; the Ultra-only account's facade, while the mode is in effect and Firebase is signed in as that account, locked or not
    /// (only a session answer clears a lock, as the paused profile's check does); else nil. With the mode absent the answer is today's: a Vault or gPodder profile gets no `/auth/session` call. A
    /// process that attaches no sync profile (a Mac test host, the developer's real app) asks nothing, Ultra-only included: the
    /// session answer records the account's tier and identifies RevenueCat.
    @MainActor static func launchSessionTarget(wired: (any SyncClient)?, attachesSyncProfile: Bool, isSyncPaused: Bool,
                                               activeProfile: ServerProfile?,
                                               ultraAccounts: UltraAccountResolver?) -> LaunchSessionTarget? {
        if let client = wired as? YourPodsProClient { return .wired(client) }
        guard attachesSyncProfile else { return nil }
        if isSyncPaused, let active = activeProfile, active.profileType == .yourpodsPro,
           let sessionOnly = SyncClientFactory.makeClient(for: active) as? YourPodsProClient {
            return .paused(sessionOnly)
        }
        // Only the Ultra-only account gets this check: with the mode absent the answer stays today's nil.
        guard let ultraAccounts, ultraAccounts.ultraOnlyAccount != nil else { return nil }
        guard let api = ultraAccounts.sessionAPI() else {
            Logger(subsystem: "com.yourpods", category: "ultra")
                .info("⟦ULTRA⟧ launch session check skipped: the Ultra-only account is signed out")
            return nil
        }
        return .ultraOnly(api)
    }

    /// Clears a stored Ultra-only mode that names the active profile, which it may never do.
    ///
    /// Such a value is never the mode in effect (the resolver reads it as absent), but it would come back into effect at a later switch
    /// to a gPodder or Vault profile, with no warning ever shown. It arises when a profile the stored mode names becomes active by a
    /// path that does not clear it: the excluded same-server combination, where "Set Active" goes as today, or a kill between a move's
    /// switch and the coordinator's own clear. Run first at every activation (`player.onSyncClientChanged`) and once at launch.
    @MainActor static func clearStoredModeNamingTheActiveProfile(activeProfileID: String?, accounts: UltraAccountResolver) {
        guard UltraChoicePolicy.shouldClearStoredMode(activeProfileID: activeProfileID,
                                                      storedModeProfileID: accounts.storedModeProfileID) else { return }
        Logger(subsystem: "com.yourpods", category: "ultra")
            .notice("⟦ULTRA⟧ the stored Ultra-only mode named the active profile: clearing it")
        accounts.clearUltraOnly()
    }

    /// The Ultra-only account's launch check: `POST /auth/session`, applied (`applyServerSession` files no Pro verdict for the
    /// active profile), then RevenueCat identified by the account's Firebase UID. No Sync Unlock proof: an Ultra-only
    /// account's Pro does not unlock this device's sync, and `POST /auth/sync-unlock` is not on its allow-list.
    @MainActor static func runUltraOnlySessionCheck(api: any YourPodsAccountAPI,
                                                    subscriptions: SubscriptionManager) async throws {
        let session = try await api.validateSession()
        subscriptions.applyServerSession(session)
        if let uid = session.user.firebaseUid {
            subscriptions.identify(firebaseUID: uid,
                                   earlyAdopterPricingEligible: session.earlyAdopterPricingEligible ?? false)
        } else {
            Logger(subsystem: "com.yourpods", category: "ultra")
                .error("⟦ULTRA⟧ the Ultra-only session carries no Firebase UID: RevenueCat is not identified")
        }
    }
}
