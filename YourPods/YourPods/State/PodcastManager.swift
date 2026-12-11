import Foundation
import SwiftData
import os

/// Sendable result from a concurrent RSS feed fetch.
/// Contains only value types — safe to pass across actor boundaries.
struct FeedFetchResult: Sendable {
    let url: String
    let authHeader: String?
    let parsed: ParsedPodcast
    let episodes: [ParsedEpisode]
}

/// What happens to a show's downloads when it leaves the library.
enum UnsubscribeDownloads: Sendable {
    /// Keep the files, as Not Subscribed downloads with the show's cleanup policy captured.
    case keep
    /// Delete the files and their records.
    case delete
}

/// Manages podcast subscriptions, episode data, feed refreshing, and gPodder sync.
@Observable
@MainActor
final class PodcastManager {
    private let logger = Logger(subsystem: "com.yourpods", category: "PodcastManager")
    @ObservationIgnored var episodeNotificationService = NewEpisodeNotificationService.shared
    @ObservationIgnored private var activeNotificationDrainToken: UUID?
    /// Server-push failures go to the shared `sync` category (the one
    /// used for sync work) so they surface alongside the rest of the sync
    /// trail rather than only under this file's own category.
    private let syncLogger = Logger(subsystem: "com.yourpods", category: "sync")

    var subscriptions: [Podcast] = [] { didSet { refreshFeedPrivacy() } }
    /// Tells Library and CarPlay to reread group metadata and assignments even when the show's list is unchanged.
    private(set) var groupLibraryRevision: UInt = 0
    var isRefreshing = false

    /// The pause a 429 from the YourPods server sets for sync traffic (gap5-3). The Pro client reports into it from
    /// its response boundary (`setSyncClient` installs the hook); the sync operations that would send ask it first.
    /// Never consulted by the `/account/*` calls, which are the user's own actions.
    let syncBackoff = SyncBackoff()

    /// The flush and drain a bulk "Mark as Played" starts after queueing its plays. Held so a test can await it.
    @ObservationIgnored private(set) var bulkPlayedUploadTask: Task<Void, Never>?

    /// The server pushes an undo of a bulk action starts. Held so a test can await it.
    @ObservationIgnored private(set) var bulkUndoPushTask: Task<Void, Never>?

    /// Published after reconciling a batch so recent lists can recheck episodes when the subscribed shows stay the same.
    private(set) var libraryReloadCount = 0
    
    /// Whether a sync cycle (refreshAndSync) is currently in progress.
    /// Used by loadSubscriptions to avoid blanking the library mid-sync.
    var isSyncing = false

    /// Fired once when a sync pipeline ends, run to the end or cancelled: from the pipeline task's `defer` in
    /// `refreshAndSyncReportingOutcome`, after `isSyncing` is false and the pipeline is no longer in flight. A caller that
    /// joined the pipeline does not fire it again. `YourPodsApp` wires it to the Ultra scheduler's `kick()`:
    /// the scheduler listens for a sync ending and never starts one.
    @ObservationIgnored var onSyncCompleted: (@MainActor () -> Void)?
    
    /// Run by `refreshAndSyncReportingOutcome` as the last step of the pipeline, after the profile's orchestrator, the auto-hide
    /// sweep, the action-map prune, alert delivery, the second lease guard and the outcome (so nothing it does changes what the sync
    /// reports), and only while it has not been cancelled. `YourPodsApp` wires it to
    /// `UltraAfterSyncPass.run()`, which drains Ultra's outboxes in Ultra-only mode and does nothing otherwise.
    /// It belongs to this one entry point, never to an orchestrator, and it fails nothing: the pass throws nothing and this
    /// property has no error channel.
    @ObservationIgnored var afterSyncPass: (@MainActor () async -> Void)?
    
    /// Why podcasts left this device's library, as `onSubscriptionsLeftLibrary` reports it.
    enum SubscriptionRemovalCause: Sendable {
        /// The listener unsubscribed on this device (`removeSubscription`).
        case userUnsubscribed
        /// A completed subscription pull named them in `delta.remove` while this profile held them (`syncSubscriptionsBody` Step 3).
        case serverRemoved
    }

    /// Told when podcasts leave this device's library by a removal event, and only then: an explicit unsubscribe, or a subscription
    /// pull's `delta.remove` naming shows this profile held. Never for a full-list difference (Step 5b), a feed move, a profile
    /// switch or clear, a failed or cancelled sync, or an empty or unloaded library. `YourPodsApp` wires it to Ultra's unfollow
    /// outbox, which records only in Ultra-only mode. It only observes: it runs synchronously, after the
    /// removal is done, and changes nothing about what a sync sends or stores.
    @ObservationIgnored var onSubscriptionsLeftLibrary: (@MainActor (_ feedUrls: [String], _ cause: SubscriptionRemovalCause) -> Void)?
    
    /// In-flight sync task for single-flight guard.
    /// Late callers join this task instead of starting a parallel sync.
    private var syncTask: Task<SyncRunOutcome, Never>?
    private var syncRunID: UUID?
    private var discoveryBindingFailureRunID: UUID?
    private(set) var discoveryBindingUnavailable = false
    private var wiredDiscoveryProfileKey: String?
    private var wiredDiscoveryOwnerKey: String?
    @ObservationIgnored let discoveryCoordinator = EpisodeDiscoveryCoordinator()
    #if os(macOS)
    @ObservationIgnored var onMacAgentProfileRemoval: (@MainActor (String) -> Void)?
    #endif

    /// What a sync pipeline produced, and whether it ran to the end. A cancelled pipeline
    /// returns early with partial results; `completed` is how a caller tells the two apart
    /// — its own `Task.isCancelled` cannot, since cancelling the pipeline (lifecycle,
    /// displacement) does not cancel the callers awaiting it. A cycle that ran only its local half
    /// because the server refused the subscription pull (`serverHalfFailedThisCycle`) is not `completed`
    /// either: only a finished cycle may stamp the foreground debounce.
    struct SyncRunOutcome: Sendable {
        let conflicts: [SyncConflict]
        let completed: Bool
        /// Why a cycle that is not `completed` stopped short, for the log: its server half did not run to the end (a refused
        /// subscription pull, or a 429's Retry-After still running) and it ran the local half only. False for a cycle that
        /// was cancelled or finished.
        let serverHalfFailed: Bool

        init(conflicts: [SyncConflict], completed: Bool, serverHalfFailed: Bool = false) {
            self.conflicts = conflicts
            self.completed = completed
            self.serverHalfFailed = serverHalfFailed
        }
    }

    /// Set when the subscription pull met a fatal answer (401, 403, "account pending") during the current
    /// pipeline: the cycle ran its local half only. Such a cycle is not `completed`, so it does not stamp the
    /// foreground debounce, or the next automatic sync would be suppressed for minutes while the server half had not
    /// run. Reset at the start of each pipeline.
    @ObservationIgnored private var serverHalfFailedThisCycle = false

    /// Whether the in-flight `syncTask` is a background sync. Used by the
    /// single-flight guard so a user-initiated foreground refresh does not adopt
    /// an in-flight background sync (which defers RSS refresh to last). See
    /// `SyncCoalescing`.
    private var syncTaskIsBackground = false

    /// The local profile id the in-flight `syncTask` was started for. A pipeline keeps the client and orchestrator of the
    /// profile it started on but reads `activeProfileId`, `subscriptions` and the pending adds live, so it is only joined by
    /// a caller on that same profile (`refreshAndSync`).
    private var syncTaskProfileId: String?

    /// Cancel actions for tracked auxiliary syncs — direct
    /// syncSubscriptions/syncEpisodeActions calls from view tasks (force
    /// pull/push, onboarding, profile activation, vault promotion, activity
    /// refresh, per-track playback sync). Keyed by UUID; entries remove
    /// themselves when their sync completes.
    private var trackedSyncCancellations: [UUID: () -> Void] = [:]

    /// Cancel the in-flight shared sync pipeline and all tracked auxiliary
    /// syncs, if any.
    ///
    /// Called from lifecycle handlers on backgrounding: view-initiated syncs
    /// (pull-to-refresh, Home buttons, force pull, onboarding flows) are
    /// started from tasks that no lifecycle hook can reach, so without this
    /// the pipeline keeps opening SQLite write transactions in the background
    /// (0xDEAD10CC exposure).
    func cancelActiveSync() {
        syncTask?.cancel()
        for cancel in trackedSyncCancellations.values { cancel() }
    }

    /// Run a sync operation as a tracked, cancellable task.
    ///
    /// Two-way cancellation: `cancelActiveSync()` (lifecycle) cancels the
    /// task via the registry, AND the caller's own cancellation propagates in
    /// via `withTaskCancellationHandler` — so wrapping the sync entry points
    /// in this does not break the orchestrator pipeline's existing
    /// cancellation chain.
    private func withTrackedSync<T: Sendable>(
        _ operation: @escaping @MainActor () async throws -> T
    ) async throws -> T {
        let id = UUID()
        let task = Task { @MainActor in
            try await operation()
        }
        trackedSyncCancellations[id] = { task.cancel() }
        defer { trackedSyncCancellations[id] = nil }
        return try await withTaskCancellationHandler {
            try await task.value
        } onCancel: {
            task.cancel()
        }
    }
    
    /// Set when any sync backend (Pro or gPodder) returns an error, so the UI
    /// can show a banner. Cleared on the next successful sync or user dismissal.
    var lastSyncError: String?
    
    /// Progress of the current subscription sync: (completed, total).
    /// Nil when no sync is in progress.
    var subscriptionSyncProgress: (completed: Int, total: Int)?
    
    private let modelContext: ModelContext
    private let rssService: FeedFetching
    private var syncClient: (any SyncClient)?

    /// Whether a sync profile is attached. The importer uses it to decide on its one follow-up sync.
    var hasSyncClient: Bool { syncClient != nil }

    #if DEBUG
    /// Test seam: runs right before an imported show is persisted (ImportLibraryTests).
    @ObservationIgnored var importPersistHook: (@MainActor () -> Void)?
    #endif

    /// Asked before any non-nil client is wired. `YourPodsApp.init` assigns it before the
    /// launch rewire. nil, as in every unit test, admits everything.
    @ObservationIgnored weak var syncAdmission: (any SyncAdmission)?

    /// True while the gate keeps the active profile's client unwired. The profile, credentials,
    /// library, queue and downloads are kept, and the app runs as Vault.
    private(set) var isSyncPaused = false

    /// The **profile's** device id — a gPodder API path parameter and the Pro API's
    /// `deviceId` field, shareable across installs. Never the stamp for
    /// `EpisodeAction.device`: see the note on `PlayerManager.deviceId`.
    private var deviceId = "swift-client"

    // References to other managers for cleanup
    var downloadManager: DownloadManager? {
        didSet {
            // A download that lands after its episode was played gets the show's cleanup policy.
            downloadManager?.onPlayedEpisodeLanded = { [weak self] guid, podcastUrl in
                self?.applyCleanupToLandedDownload(guid: guid, podcastUrl: podcastUrl)
            }
            downloadManager?.acceptedDownloadOriginIsAuthorized = { [weak self] origin in
                self?.captureDiscoveryLease()?.ownerKey == origin.ownerKey
            }
        }
    }
    var settingsManager: SettingsManager?
    /// Weak reference to PlayerManager — used to forward `setSyncClient`
    /// so that queue sync is wired at every call site, not just cold start.
    weak var playerManager: PlayerManager? { didSet { refreshFeedPrivacy() } }
    /// Badge service for updating app icon badge count after new episodes.
    var badgeService: BadgeService?
    
    /// Map of episodeGuid → latest EpisodeAction (for sync lookups).
    /// Forwarded from EpisodeActionSyncService for backward compatibility.
    var actionMap: [String: EpisodeAction] {
        get { episodeActionSync.actionMap }
    }
    
    /// Isolated service owning episode action sync, action map, and conflict tracking.
    private(set) var episodeActionSync: EpisodeActionSyncService!

    #if DEBUG
    func testableReplaceEpisodeActionSync(_ service: EpisodeActionSyncService) {
        episodeActionSync = service
    }
    #endif

    /// Bulk / multi-select episode actions and their undo records.
    private(set) var bulkActions: EpisodeBulkActionService!

    /// Annotation (notes) CRUD and sync service. Available to all users locally;
    /// sync calls are gated on Pro in the orchestrator.
    private(set) var annotationService: AnnotationService!

    /// The translation records this device holds. Nil only when Application Support cannot be located;
    /// readers then translate for the open sheet alone and save nothing.
    @ObservationIgnored var translations: TranslationLibrary?
    
    /// Background write actor for sync pipeline writes (episode actions, feed
    /// application, subscription persistence). Lazy context created inside actor
    /// isolation — avoids the @ModelActor main-thread executor gotcha.
    let syncStore: SyncStore
    
    /// Network monitor for checking WiFi vs cellular before autodownloads.
    var networkMonitor: NetworkMonitoring?
    
    /// Interacted episode GUIDs per podcast URL (marks episodes as "seen")
    private var interactedKeys: [String: Set<String>] = [:]

    /// Watch actions for episodes this phone has not seen yet. Tests inject a suite-backed store.
    var pendingWatchActions = PendingWatchActionStore()
    
    // MARK: - Disk Write Throttle
    
    /// Minimum interval between disk saves for progress-only updates (seconds).
    /// Reduces disk write rate from ~95 KB/s to ~8 KB/s during sustained playback.
    /// See: Crash 1 — excessive disk writes (bug_type 145, Incident 6AA549C6).
    private static let progressSaveInterval: TimeInterval = 60
    
    /// Timestamp of the last progress-triggered `modelContext.save()`.
    private var lastProgressSaveTime = Date.distantPast
    
    /// Tracks progress-triggered saves this session for budget monitoring.
    /// Exposed as `private(set)` so tests can assert on throttle behavior.
    private(set) var progressSaveCount = 0
    
    init(modelContext: ModelContext, feedFetcher: FeedFetching = RSSService(),
         storeURLProvider: @escaping @Sendable () -> URL? = { YourPodsApp.modelStoreURL() },
         storeHealthCheck: @escaping @Sendable () -> Bool = {
             StoreHealthProbe.rawWriteProbe(storeURL: YourPodsApp.modelStoreURL())
         }, discoveryRetirementWillCommit: (@Sendable () async -> Void)? = nil,
         discoverySuppressionWillCommit: (@Sendable () async -> Void)? = nil) {
        self.modelContext = modelContext
        self.rssService = feedFetcher
        self.syncStore = SyncStore(
            container: modelContext.container,
            storeURL: storeURLProvider(),
            storeHealthCheck: storeHealthCheck,
            discoveryRetirementWillCommit: discoveryRetirementWillCommit,
            discoverySuppressionWillCommit: discoverySuppressionWillCommit
        )
        // Configure the main context merge policy:
        // Prevents NSMergeConflict crashes when both SyncStore and main
        // context save the same row (e.g. progress timer vs sync).
        // NOTE: enableAutomaticMerging() was removed — it caused the viewContext
        // to merge EVERY background batch save on the main queue, accumulating
        // into watchdog-killing main-thread blocking. Instead, we reconcile
        // once at the end of each sync cycle via refreshAllFromStore().
        modelContext.applyObjectTrumpMergePolicy()
        // Create episode action service with closure-based DI.
        // Closures capture `self` weakly to avoid retain cycles.
        self.episodeActionSync = EpisodeActionSyncService(
            modelContext: modelContext,
            subscriptionsProvider: { [weak self] in self?.subscriptions ?? [] },
            syncClientProvider: { [weak self] in self?.syncClient },
            profileIdProvider: { [weak self] in self?.activeProfileId },
            deviceIdProvider: { InstallIdentity.installId },
            storeHealthCheck: storeHealthCheck,
            // Read lazily: `settingsManager` is assigned AFTER this init, and the user can
            // change the value at any time. The fallback is the shipped default, never 0 —
            // a nil settingsManager must not read as "the clause is switched off".
            completionRemainingProvider: { [weak self] in
                self?.settingsManager?.completionRemainingSeconds
                    ?? EpisodeCompletionRule.defaultCompletionRemainingSeconds
            },
            // Completion authority follows the active profile, so a paused Pro profile keeps it (lifecycle-4).
            profileTypeProvider: { [weak self] in self?.settingsManager?.activeProfile?.profileType },
            syncStore: syncStore
        )
        // Wire callbacks after init (can't capture self in stored-property init)
        self.episodeActionSync.onMainContextRefreshNeeded = { [weak self] in
            self?.reconcileAfterBackgroundWrites()
        }
        self.episodeActionSync.currentlyPlayingGuidProvider = { [weak self] in
            self?.playerManager?.currentEpisodeGuid
        }
        self.episodeActionSync.syncBackoff = syncBackoff
        self.episodeActionSync.pausedProfileProvider = { [weak self] in
            guard let self else { return false }
            return self.isSyncPaused && self.activeProfileId != nil
        }
        self.annotationService = AnnotationService(modelContext: modelContext)
        self.bulkActions = EpisodeBulkActionService(
            modelContext: modelContext,
            episodeActionSync: episodeActionSync
        )
        loadSubscriptions()
    }
    
    /// Refresh the main context after SyncStore has written to the shared SQLite store.
    ///
    /// Faults all materialized objects back to the persistent store's current state,
    /// then reloads the subscriptions array so the UI sees background changes.
    ///
    /// This runs once at the end of each sync operation — NOT per-batch-save.
    /// A full sync cycle typically triggers 1-2 reconcile calls, keeping
    /// main-thread blocking to a single ~200ms window instead of the
    /// continuous blocking from automaticallyMergesChangesFromParent.
    func reconcileAfterBackgroundWrites() {
        // Silent-no-op detector: refreshAllFromStore() is the load-bearing step that
        // makes background SyncStore inserts visible to the main context. If the
        // underlying NSManagedObjectContext can't be resolved (e.g. a SwiftData
        // internals change), refreshAllObjects() never runs and feeds appear stale.
        if modelContext.underlyingNSContext == nil {
            logger.error("reconcileAfterBackgroundWrites: underlyingNSContext is nil — refreshAllFromStore() is a NO-OP; background writes stay invisible until a cold fetch. Feeds will appear stale.")
        }
        modelContext.refreshAllFromStore()
        loadSubscriptions()
        libraryReloadCount += 1
    }

    /// Adds one show a background persist just inserted to `subscriptions`, in its `sortOrder` place, with one fetch of
    /// that row instead of `reconcileAfterBackgroundWrites`' whole-library reload, which an import paid once per show.
    /// Falls back to the whole reload when the row can't be fetched.
    func joinInsertedPodcast(url: String) {
        // Another add may have reloaded the library while this insertion was suspended.
        guard !subscriptions.contains(where: { $0.url == url }) else { return }
        var descriptor = FetchDescriptor<Podcast>(predicate: #Predicate { $0.url == url })
        descriptor.fetchLimit = 1
        do {
            if let podcast = try modelContext.fetch(descriptor).first {
                let index = subscriptions.firstIndex { $0.sortOrder > podcast.sortOrder } ?? subscriptions.endIndex
                subscriptions.insert(podcast, at: index)
                return
            }
            logger.error("joinInsertedPodcast: the inserted show wasn't found; reloading the library")
        } catch {
            logger.error("joinInsertedPodcast: fetch failed, reloading the library: \(error.localizedDescription)")
        }
        reconcileAfterBackgroundWrites()
    }
    
    func setSyncClient(_ client: (any SyncClient)?, deviceId: String) {
        if let client, let admission = syncAdmission, !admission.admits(client) {
            logger.info("⟦unlock⟧ sync locked: refused \(String(describing: type(of: client)), privacy: .public), running as Vault")
            pauseSync(deviceId: deviceId)
            return
        }
        isSyncPaused = false
        // The client being replaced stops reporting: a request still in flight for it may be answered "account
        // pending" after the user has unlocked, and that late answer must not re-lock the account.
        releaseAccountLockReporting(of: self.syncClient)
        self.syncClient = client
        self.deviceId = deviceId
        let binding = discoveryProfileBinding
        wiredDiscoveryProfileKey = binding.key
        wiredDiscoveryOwnerKey = resolvedDiscoveryOwner(client: client, binding: binding)
        discoveryBindingUnavailable = false
        // The server answers 403 "account pending" on every route behind RequireSync, so the client reports it from
        // its response boundary: the gate learns of the lock from whichever writer or reader meets it first, not
        // only from the subscription pull (which a background sync reaches last). Idempotent at the gate.
        (client as? YourPodsProClient)?.accountLockHook.set { [weak self] in
            Task { @MainActor in self?.syncAdmission?.serverReportedAccountLocked() }
        }
        // A 429 on a sync route says the household's per-IP bucket is empty: the client reports its Retry-After here and
        // sync traffic waits it out (gap5-3). The pause outlives the client: it is the address's, not the account's. But it
        // is the YourPods server's bucket: wiring a client that does not talk to that server (a gPodder profile, Vault)
        // lifts it, because the flush and the drains that consult it would otherwise hold that profile's traffic too.
        let backoff = syncBackoff
        if !(client is YourPodsProClient) { backoff.clear() }
        (client as? YourPodsProClient)?.rateLimitHook.set { seconds in backoff.note(retryAfterSec: seconds) }
        // Forward to PlayerManager so queue sync, playback sync, and
        // nowPlaying reconciliation all have the correct client wired.
        // Without this, PlayerManager.syncClient stays nil after
        // onboarding or profile switches — queue sync silently skips.
        playerManager?.setSyncClient(client, deviceId: deviceId)
    }
    
    /// The outcome of `reconcileSyncAccess`.
    enum SyncAccessReconcile: Equatable {
        case unchanged
        case paused
        case resumed
    }

    /// Re-applies the gate after the unlock state changed: pauses a wired client the gate no
    /// longer admits, or wires the paused active profile again. The caller starts a sync after `.resumed`.
    func reconcileSyncAccess(
        activeProfile: ServerProfile?,
        makeClient: (ServerProfile) -> (any SyncClient)?
    ) -> SyncAccessReconcile {
        guard let admission = syncAdmission else { return .unchanged }
        if let client = syncClient {
            guard !admission.admits(client) else { return .unchanged }
            logger.info("⟦unlock⟧ sync locked while wired: pausing")
            pauseSync(deviceId: deviceId)
            return .paused
        }
        guard isSyncPaused else { return .unchanged }
        guard let profile = activeProfile, let client = makeClient(profile) else {
            logger.debug("⟦unlock⟧ sync paused, nothing to resume: no active sync profile or it builds no client")
            return .unchanged
        }
        setSyncClient(client, deviceId: profile.deviceId)
        guard !isSyncPaused else { return .unchanged }
        logger.info("⟦unlock⟧ sync unlocked: resumed the active profile")
        return .resumed
    }

    /// Unwires the client without touching the profile, library, queue or downloads.
    /// The player is suspended, not signed out: it keeps the Pro queue-sync baseline and the tier verdict.
    private func pauseSync(deviceId: String) {
        isSyncPaused = true
        releaseAccountLockReporting(of: syncClient)
        syncClient = nil
        self.deviceId = deviceId
        playerManager?.suspendSyncClient(deviceId: deviceId)
    }

    /// Stops a client that is being unwired from reporting "account pending" to the gate, or a 429 to the pause.
    private func releaseAccountLockReporting(of client: (any SyncClient)?) {
        (client as? YourPodsProClient)?.accountLockHook.set(nil)
        (client as? YourPodsProClient)?.rateLimitHook.set(nil)
    }

    /// Whether a play-state write is recorded for upload: a live client, or a profile paused by the Sync Unlock gate that
    /// will resume (see `EpisodeActionSyncService.recordsPlayStateForUpload`).
    var recordsPlayStateForUpload: Bool { episodeActionSync.recordsPlayStateForUpload }

    /// The currently wired sync client (for migration/downcast in onboarding).
    var currentSyncClient: (any SyncClient)? { syncClient }

    /// Records that the current cycle skipped its server half because a 429's Retry-After is still running: the cycle
    /// is not `completed` (so it does not stamp the foreground debounce) and the sync banner says the server is busy.
    func skipServerHalfForRateLimit(remaining: TimeInterval) {
        serverHalfFailedThisCycle = true
        lastSyncError = YourPodsProError.rateLimited(retryAfterSec: Int(remaining.rounded(.up))).errorDescription
    }

    /// Whether a `refreshAndSync` pipeline exists (running, or cancelled and unwinding).
    var hasSyncPipelineInFlight: Bool { syncTask != nil }
    
    /// Migrate local subscriptions and episode actions to YourPods Pro.
    /// Must be called while a `YourPodsProClient` is the active sync client.
    /// Safe to call from `@MainActor` — does not expose or downcast the actor client.
    func migrateLocalDataToPro() async throws -> (subscriptions: Int, actions: Int) {
        guard let client = syncClient as? YourPodsProClient else {
            throw PromotionError.profileNotFound  // No Pro client wired
        }
        let subs = subscriptions.map(\.url)
        let actions = allEpisodeActions()
        let result = try await client.migrate(subscriptions: subs, episodeActions: actions)
        return (result.subscriptionsImported, result.episodeActionsImported)
    }
    
    /// All stored episode actions (for Pro migration upload).
    func allEpisodeActions() -> [EpisodeAction] {
        Array(actionMap.values)
    }
    
    // MARK: - Profile-scoped Subscription URLs
    
    /// The currently active profile ID (read from SettingsManager's UserDefaults key).
    var activeProfileId: String? {
        UserDefaults.standard.string(forKey: "activeProfileId")
    }
    
    /// Get the set of podcast URLs associated with a profile.
    private func subscriptionUrls(for profileId: String) -> Set<String> {
        guard let data = UserDefaults.standard.data(forKey: "subscriptionUrls_\(profileId)"),
              let urls = try? JSONDecoder().decode(Set<String>.self, from: data) else {
            return []
        }
        return urls
    }
    
    /// The feed URLs the active profile's library holds (`subscriptionUrls_<id>`), as stored now; empty with no active profile. Read
    /// only. Both removal events take a URL out of it before `onSubscriptionsLeftLibrary` fires, and every subscribe (an add here, or
    /// a pull's addition, before its feed arrives) puts it back, so Ultra's unfollow drain reads it as "this device's library".
    /// Unlike `subscriptions`, it never holds a row a sync has just removed.
    var activeProfileSubscriptionUrls: Set<String> {
        guard let profileId = activeProfileId else { return [] }
        return subscriptionUrls(for: profileId)
    }

    /// Save the set of podcast URLs for a profile.
    private func saveSubscriptionUrls(_ urls: Set<String>, for profileId: String) {
        if let data = try? JSONEncoder().encode(urls) {
            UserDefaults.standard.set(data, forKey: "subscriptionUrls_\(profileId)")
        }
    }
    
    /// Every feed URL a saved profile other than `profileId` holds.
    ///
    /// All profiles share one store of `Podcast` rows and each library is a filter over it (`subscriptionUrls_<id>`), so a row
    /// this profile no longer follows can still be another profile's. The saved profile list is the roster, not the
    /// `subscriptionUrls_` keys in the defaults: a key can outlive its profile (Change Password's completion removes the
    /// profile without `clearProfileData`), and counting one would keep a show nobody follows forever. A Vault profile is a
    /// saved profile like any other. `subscriptionUrls_global` is never written (`associateWithCurrentProfile` needs an
    /// active profile), so the `"global"` fallback id holds nothing; with no active profile every saved profile is "other".
    /// An unreadable list names no profile, so nothing is held and a removal deletes, as it did before this guard.
    private func subscriptionUrlsHeldByOtherProfiles(excluding profileId: String) -> Set<String> {
        ServerProfile.loadSaved().filter { $0.id != profileId }
            .reduce(into: Set<String>()) { $0.formUnion(subscriptionUrls(for: $1.id)) }
    }

    /// Associate a podcast URL with the current active profile.
    func associateWithCurrentProfile(url: String) {
        guard let profileId = activeProfileId else { return }
        var urls = subscriptionUrls(for: profileId)
        urls.insert(url)
        saveSubscriptionUrls(urls, for: profileId)
    }
    
    /// Remove a podcast URL from the current active profile.
    func disassociateFromCurrentProfile(url: String) {
        guard let profileId = activeProfileId else { return }
        var urls = subscriptionUrls(for: profileId)
        urls.remove(url)
        saveSubscriptionUrls(urls, for: profileId)
        clearAutomaticGroupAssignments(forProfileId: profileId) { feedURL, _ in feedURL == url }
    }
    
    /// Moves URL-keyed state after the existing podcast row has been renamed and saved.
    private func migrateSubscriptionURL(from oldUrl: String, to newUrl: String) {
        guard oldUrl != newUrl else { return }
        settingsManager?.migrateRecentlyUpdatedLimitOverride(from: oldUrl, to: newUrl)

        guard let profileId = activeProfileId else { return }
        var urls = subscriptionUrls(for: profileId)
        urls.remove(oldUrl)
        urls.insert(newUrl)
        saveSubscriptionUrls(urls, for: profileId)

        var automatic = automaticGroupAssignments(forProfileId: profileId)
        if let placement = automatic.removeValue(forKey: oldUrl) {
            if automatic[newUrl] == nil { automatic[newUrl] = placement }
            saveAutomaticGroupAssignments(automatic, forProfileId: profileId)
        }
    }

    // MARK: - Context Persistence
    
    /// Save the SwiftData model context. Used by views for lightweight changes (e.g., groupId).
    ///
    /// Routes through `guardedSave` so the commit runs INSIDE the suspension
    /// assertion. The previous shape (guarded probe, then raw
    /// `modelContext.save()`) released the assertion before the actual commit
    /// began — the lock-holding write transaction ran unprotected (TOCTOU).
    /// Throws `StoreError.storeUnhealthy` if the probe or save fails.
    func saveContext() throws {
        guard modelContext.guardedSave(storeURL: YourPodsApp.modelStoreURL()) else {
            throw StoreError.storeUnhealthy
        }
    }
    
    // MARK: - Vault → Sync Promotion
    
    /// Turns the Vault profile into a Nextcloud, gpodder.net or other gPodder profile and uploads its subscriptions.
    /// The gate is asked first (the backstop beside `setSyncClient`), then the connection is checked, and only
    /// then is anything rewritten. It does not sync: the caller runs `refreshAndSync` next, so the first sync goes
    /// through the profile's orchestrator like every other.
    /// - Returns: how many subscriptions were uploaded.
    @MainActor
    /// One explicit promotion request owns the active lifetime present when it was requested,
    /// even when it deliberately selects an inactive source profile.
    struct PromotionSource {
        let profile: ServerProfile
        let activeID: String?
        let bindingKey: String
        let lease: EpisodeDiscoveryLease
    }

    func capturePromotionSource(profileID: String, defaults: UserDefaults) async throws -> PromotionSource {
        try Task.checkCancellation()
        guard let source = ServerProfile.loadSaved(from: defaults).first(where: { $0.id == profileID }) else {
            throw PromotionError.profileNotFound
        }
        let binding = discoveryProfileBinding
        if captureDiscoveryLease() == nil {
            // A new explicit retry may recover a failed publication. This is never called by a
            // continuation resuming validation: that continuation validates its original token.
            let client = syncClient
            guard discoveryOwnerForBinding(profile: binding.profile, activeProfileID: binding.id, client: client) != nil else {
                throw CancellationError()
            }
            try await withDiscoveryBindingPublication(profile: binding.profile, activeProfileID: binding.id, client: client) {
                guard self.discoveryProfileBinding.id == binding.id,
                      self.discoveryProfileBinding.key == binding.key,
                      ServerProfile.loadSaved(from: defaults).first(where: { $0.id == profileID }) == source else {
                    throw DiscoveryPublicationError.savedProfilesChanged
                }
            }
        }
        try Task.checkCancellation()
        guard let lease = captureDiscoveryLease(), discoveryProfileBinding.id == binding.id,
              discoveryProfileBinding.key == binding.key,
              ServerProfile.loadSaved(from: defaults).first(where: { $0.id == profileID }) == source else {
            throw CancellationError()
        }
        return PromotionSource(profile: source, activeID: binding.id, bindingKey: binding.key, lease: lease)
    }

    func validatePromotionSource(_ source: PromotionSource, defaults: UserDefaults,
                                 requiringLiveLease: Bool = true) throws {
        try Task.checkCancellation()
        guard (!requiringLiveLease || discoveryCoordinator.isCurrent(source.lease)),
              discoveryProfileBinding.id == source.activeID,
              discoveryProfileBinding.key == source.bindingKey,
              ServerProfile.loadSaved(from: defaults).first(where: { $0.id == source.profile.id }) == source.profile else {
            throw CancellationError()
        }
    }

    private func activatePromotedProfile(_ profile: ServerProfile, client: any SyncClient) {
        if let settingsManager { settingsManager.activeProfileId = profile.id }
        else { UserDefaults.standard.set(profile.id, forKey: "activeProfileId") }
        switchActiveProfile(to: profile.id)
        setSyncClient(client, deviceId: profile.deviceId)
    }

    func promoteVaultToSync(
        profile: ServerProfile,
        client: GPodderClient,
        server: ServerForm,
        defaults: UserDefaults = .standard
    ) async throws -> Int {
        // A locked device converts nothing and contacts no server. The saved Vault profile stays byte-identical.
        if let admission = syncAdmission, !admission.admits(client) {
            logger.info("⟦unlock⟧ promotion refused: sync locked")
            throw SyncUnlockError.locked
        }
        let source = try await capturePromotionSource(profileID: profile.id, defaults: defaults)
        // If this throws, the profile stays Vault: nothing has been written yet.
        _ = try await client.getSubscriptionChanges(deviceId: server.effectiveDeviceID, since: 0)
        try validatePromotionSource(source, defaults: defaults)

        let originalProfiles = ServerProfile.loadSaved(from: defaults)
        var profiles = originalProfiles
        guard let idx = profiles.firstIndex(where: { $0.id == profile.id }) else {
            logger.error("⟦setup⟧ promotion: profile \(profile.id, privacy: .public) is not among the saved profiles")
            throw PromotionError.profileNotFound
        }
        profiles[idx].baseUrl = server.trimmedURL
        profiles[idx].username = server.trimmedUsername
        profiles[idx].deviceId = server.effectiveDeviceID
        profiles[idx].profileType = server.profileType
        profiles[idx].storedAuthMethod = server.authMethod
        if profiles[idx].name == "Vault Mode" {
            profiles[idx].name = server.effectiveName
        }
        let encoded = try JSONEncoder().encode(profiles)
        let converted = profiles[idx]
        let oldOwner = EpisodeDiscoveryOwner.key(profile: originalProfiles[idx], activeProfileID: profile.id)
        let newOwner = EpisodeDiscoveryOwner.key(profile: converted, activeProfileID: converted.id)
        let retired: Set<String> = oldOwner == newOwner ? [] : [oldOwner]
        if !retired.isEmpty { cancelActiveSync() }
        let publishedLease = try await withDiscoveryBindingPublication(profile: converted, activeProfileID: converted.id,
            client: client, retiringOwners: retired) {
            // Our publication deliberately closed the old lease; its request ownership is
            // checked by the coordinator. The visible source/binding must still be unchanged.
            try validatePromotionSource(source, defaults: defaults, requiringLiveLease: false)
            guard ServerProfile.loadSaved(from: defaults) == originalProfiles else {
                throw DiscoveryPublicationError.savedProfilesChanged
            }
            defaults.set(encoded, forKey: "serverProfiles")
            if !KeychainHelper.shared.save(password: server.password, forProfileId: profile.id) {
                logger.error("⟦setup⟧ promotion: password could not be saved")
            }
            activatePromotedProfile(converted, client: client)
        }

        guard let publishedLease else { throw CancellationError() }
        let isStillCurrent = promotionContinuation(lease: publishedLease, profile: converted, client: client)
        guard isStillCurrent() else { throw CancellationError() }
        let localUrls = Array(subscriptionUrls(for: profile.id))
        addPendingSubscriptionAdds(localUrls, forProfileId: profile.id)
        if !localUrls.isEmpty {
            do {
                _ = try await client.updateSubscriptions(deviceId: server.effectiveDeviceID, add: localUrls, remove: [])
            } catch {
                logger.error("⟦setup⟧ promotion upload failed: \(error.localizedDescription, privacy: .public)")
                throw PromotionError.uploadFailed(error.localizedDescription)
            }
            guard isStillCurrent() else { throw CancellationError() }
            logger.info("⟦setup⟧ promotion uploaded \(localUrls.count) subscriptions")
        }
        guard isStillCurrent() else { throw CancellationError() }
        loadSubscriptions()
        return localUrls.count
    }

    /// Turns the Vault profile into the YourPods profile of an account that has already signed in, sent its proof and
    /// been identified to RevenueCat (`SyncSetupConnector.signIn`), and uploads its subscriptions through `/migrate` and its
    /// listening history as Force Push does (`uploadHistory`). It does not sync: the caller runs `refreshAndSync`
    /// next.
    ///
    /// The subscriptions come from `profile`'s own list. The fenced publication activates that captured source's
    /// action scope before reading its listening history; delayed validation cannot activate a stale request.
    /// - Returns: how many subscriptions were uploaded.
    func promoteVaultToPro(
        profile: ServerProfile,
        client: YourPodsProClient,
        email: String,
        baseUrl: String = "https://sync.yourpods.app",
        defaults: UserDefaults = .standard,
        capturedSource: PromotionSource? = nil
    ) async throws -> Int {
        // The same backstop as `promoteVaultToSync`. For a YourPods client the gate reads the active account's last
        // verdict; the server decides YourPods accounts.
        if let admission = syncAdmission, !admission.admits(client) {
            logger.info("⟦unlock⟧ promotion refused: sync locked")
            throw SyncUnlockError.locked
        }
        let source: PromotionSource
        if let capturedSource { source = capturedSource }
        else { source = try await capturePromotionSource(profileID: profile.id, defaults: defaults) }
        guard source.profile.id == profile.id else { throw CancellationError() }
        try validatePromotionSource(source, defaults: defaults)
        let originalProfiles = ServerProfile.loadSaved(from: defaults)
        var profiles = originalProfiles
        guard let idx = profiles.firstIndex(where: { $0.id == profile.id }) else {
            logger.error("⟦setup⟧ promotion: profile \(profile.id, privacy: .public) is not among the saved profiles")
            throw PromotionError.profileNotFound
        }
        profiles[idx].baseUrl = baseUrl
        profiles[idx].username = email
        profiles[idx].deviceId = "yourpodssync"
        profiles[idx].proProfileName = "yourpodssync"
        profiles[idx].profileType = .yourpodsPro
        if profiles[idx].name == "Vault Mode" {
            profiles[idx].name = email
        }
        let encoded = try JSONEncoder().encode(profiles)
        let converted = profiles[idx]
        let oldOwner = EpisodeDiscoveryOwner.key(profile: originalProfiles[idx], activeProfileID: profile.id)
        let newOwner = EpisodeDiscoveryOwner.key(profile: converted, activeProfileID: converted.id)
        let retired: Set<String> = oldOwner == newOwner ? [] : [oldOwner]
        if !retired.isEmpty { cancelActiveSync() }
        let publishedLease = try await withDiscoveryBindingPublication(profile: converted, activeProfileID: converted.id,
            client: client, retiringOwners: retired) {
            // Our publication deliberately closed the old lease; its request ownership is
            // checked by the coordinator. The visible source/binding must still be unchanged.
            try validatePromotionSource(source, defaults: defaults, requiringLiveLease: false)
            guard ServerProfile.loadSaved(from: defaults) == originalProfiles else {
                throw DiscoveryPublicationError.savedProfilesChanged
            }
            defaults.set(encoded, forKey: "serverProfiles")
            activatePromotedProfile(converted, client: client)
        }

        guard let publishedLease else { throw CancellationError() }
        let isStillCurrent = promotionContinuation(lease: publishedLease, profile: converted, client: client)
        guard isStillCurrent() else { throw CancellationError() }
        let localUrls = Array(subscriptionUrls(for: profile.id))
        addPendingSubscriptionAdds(localUrls, forProfileId: profile.id)
        if !localUrls.isEmpty || !allEpisodeActions().isEmpty {
            do {
                // The subscriptions only: `uploadHistory` sends the history.
                let result = try await client.migrate(subscriptions: localUrls, episodeActions: [])
                logger.info("⟦setup⟧ promotion migrated \(result.subscriptionsImported) subscriptions")
            } catch {
                logger.error("⟦setup⟧ promotion upload failed: \(error.localizedDescription, privacy: .public)")
                // `/migrate` is behind the sync gate: a new account stays pending until RevenueCat's webhook lands.
                if let proError = error as? YourPodsProError, proError == .accountLocked {
                    throw PromotionError.uploadPending
                }
                throw PromotionError.uploadFailed(error.localizedDescription)
            }
        }
        guard isStillCurrent() else { throw CancellationError() }
        try await handOverHiddenAndStarredEpisodes(inLibrary: Set(localUrls), isStillCurrent: isStillCurrent)
        guard isStillCurrent() else { throw CancellationError() }
        try await uploadHistory(using: client, isStillCurrent: isStillCurrent)
        guard isStillCurrent() else { throw CancellationError() }
        loadSubscriptions()
        return localUrls.count
    }

    /// A receipt of this publication, never a recapture of a possibly newer A lifetime after an await.
    private func promotionContinuation(lease: EpisodeDiscoveryLease, profile: ServerProfile,
                                       client: any SyncClient) -> @MainActor () -> Bool {
        { [weak self] in
            guard let self else { return false }
            return !Task.isCancelled && self.discoveryCoordinator.isCurrent(lease)
                && self.discoveryOwnerKey == lease.ownerKey && self.syncClient === client
                && self.discoveryProfileBinding.id == profile.id
                && self.episodeActionSync.effectiveProfileId == profile.id
        }
    }

    /// Records `urls` as pending adds of `profileId`, which need not be the active profile. A promotion does this before it
    /// uploads anything: if the upload fails, the profile's next sync sends them again (Step 5a), and does not read the shows
    /// the server lacks as deleted on another device (Step 5b) and re-file their downloads.
    private func addPendingSubscriptionAdds(_ urls: [String], forProfileId profileId: String) {
        guard !urls.isEmpty else { return }
        let key = pendingAddsKey(forProfileId: profileId)
        let pending = Set(UserDefaults.standard.stringArray(forKey: key) ?? []).union(urls)
        UserDefaults.standard.set(Array(pending), forKey: key)
    }

    /// Uploads the promoted library's listening history as Force Push does (`uploadActionMap`): only what the server lacks,
    /// each action at its own observation time, oldest first, in requests well under the server's body limit. `/migrate`
    /// took it as one body, which a long history put over that limit, and restored its positions unstamped. The server
    /// has no key that would catch a resent action, so a retry must send only what never landed, and does.
    ///
    /// A finished episode (a play at or past its total) also goes to the completion drain: a stamped play skips the server's
    /// position ≥ total auto-complete, so it would arrive unplayed. Only one the server lacks, like the
    /// history: an older completion keeps the row's `completed`, but its position lands by GREATEST and would jump a
    /// re-listen on another device to the end. Queued before the first chunk goes out, so a failed upload's retry, whose
    /// listing no longer shows what landed, still has it.
    /// - Throws: `PromotionError.uploadFailed` when the upload stopped before the end.
    private func uploadHistory(using client: YourPodsProClient, isStillCurrent: @MainActor () -> Bool) async throws {
        guard isStillCurrent() else { throw CancellationError() }
        let upload = await episodeActionSync.uploadActionMap(using: client, isStillCurrent: isStillCurrent, beforeSending: { newer in
            guard isStillCurrent() else { return }
            episodeActionSync.enqueueCompletions(newer.compactMap { action in
                guard action.action == "play", let total = action.total, total > 0,
                      let position = action.position, position >= total else { return nil }
                return PendingCompletion(
                    podcastUrl: action.podcast, episodeUrl: action.episode, episodeGuid: action.guid,
                    durationSec: Double(total), eventTime: Date(timeIntervalSince1970: TimeInterval(action.timestamp)),
                    positionSec: Double(position))
            })
        })
        guard isStillCurrent() else { throw CancellationError() }
        if let reason = upload.stoppedBy {
            logger.error("⟦setup⟧ promotion history upload stopped after \(upload.sent) action(s): \(reason, privacy: .public)")
            throw PromotionError.uploadFailed(reason)
        }
        logger.info("⟦setup⟧ promotion uploaded \(upload.sent) action(s), \(upload.skippedAlreadyOnServer) already on the server")
    }

    /// Records the library's hidden and starred episodes as pending pushes, so the first YourPods sync's drain sends
    /// them. `/migrate` carries subscriptions only and the history upload plays and completions, and a Vault profile
    /// records no pending pushes.
    /// Recorded without asking `activeProfileDrainsPendingPushes`: `promoteVaultToPro` has just made the profile a
    /// YourPods one. Left out, because the drain can't send them: a blank audio address, no feed, and a show outside
    /// `library` (the hidden and starred sets span every profile).
    private func handOverHiddenAndStarredEpisodes(inLibrary library: Set<String>,
                                                  isStillCurrent: @MainActor () -> Bool) async throws {
        guard isStillCurrent() else { throw CancellationError() }
        guard !library.isEmpty else { return }
        let handover = await hiddenAndStarredHandover(inLibrary: library)
        guard isStillCurrent() else { throw CancellationError() }
        recordHiddenAndStarredHandover(handover)
    }

    /// The hidden and starred episodes of `library` as pending pushes, ready to record (`handOverHiddenAndStarredEpisodes`).
    /// Reads only: the two sets span every profile, so this can run before the profile that will drain them is active.
    private struct HiddenAndStarredHandover {
        var hides: [(guid: String, episodeUrl: String, podcastUrl: String?, hidden: Bool)] = []
        var stars: [(guid: String, episodeUrl: String, podcastUrl: String?, favorited: Bool)] = []
    }

    private func hiddenAndStarredHandover(inLibrary library: Set<String>) async -> HiddenAndStarredHandover {
        guard !library.isEmpty else { return HiddenAndStarredHandover() }
        let hidden = episodeActionSync.hiddenEpisodeGuids
        let starred = episodeActionSync.favoriteEpisodeGuids
        let snapshots = episodeActionSync.favoriteSnapshots
        let addresses = await syncStore.episodeAddresses(forGuids: Array(hidden.union(starred)))
        func present(_ url: String?) -> String? {
            guard let url, !url.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
            return url
        }
        // Two shows can share a guid: the row of a show in this library, not whichever the store returned
        // first. With two such shows, either one: the hidden and starred sets can't tell them apart.
        func inLibrary(_ guid: String) -> EpisodeAddress? {
            addresses[guid]?.first { present($0.audioUrl) != nil && present($0.podcastUrl).map(library.contains) == true }
        }
        var hides: [(guid: String, episodeUrl: String, podcastUrl: String?, hidden: Bool)] = []
        for guid in hidden {
            guard let row = inLibrary(guid), let episodeUrl = present(row.audioUrl),
                  let podcastUrl = present(row.podcastUrl) else { continue }
            hides.append((guid: guid, episodeUrl: episodeUrl, podcastUrl: podcastUrl, hidden: true))
        }
        var stars: [(guid: String, episodeUrl: String, podcastUrl: String?, favorited: Bool)] = []
        for guid in starred {
            // A star remembers its addresses, so it is handed over even if its row is gone.
            let row = inLibrary(guid)
            guard let episodeUrl = present(snapshots[guid]?.episodeUrl) ?? present(row?.audioUrl),
                  let podcastUrl = present(snapshots[guid]?.podcastUrl) ?? present(row?.podcastUrl),
                  library.contains(podcastUrl) else { continue }
            stars.append((guid: guid, episodeUrl: episodeUrl, podcastUrl: podcastUrl, favorited: true))
        }
        return HiddenAndStarredHandover(hides: hides, stars: stars)
    }

    /// Files `handover` under the resident profile, which must already be the one whose first sync drains it. No await.
    private func recordHiddenAndStarredHandover(_ handover: HiddenAndStarredHandover) {
        episodeActionSync.recordPendingHiddenPushes(handover.hides)
        episodeActionSync.recordPendingFavoritePushes(handover.stars)
        logger.info("⟦setup⟧ promotion handed \(handover.hides.count) hidden and \(handover.stars.count) starred episode(s) to the first sync")
    }

    // MARK: - Moving a library to YourPods

    /// How many times a history item the server left out of `accepted[]` is sent again before the move gives up.
    private static let moveHistoryResends = 2

    /// Copies the active profile's library to the saved, inactive YourPods profile `profile`, then makes it the sync profile.
    /// Only the listener's explicit "Move my library" calls this: it is the one path that sends the library to our server.
    ///
    /// Adds only, and nothing is switched unless every upload succeeded (not
    /// `/migrate`, which answers 200 when a write failed):
    /// 1. The library through `POST /subscriptions/add` (`pushSubscriptions` with no removals; all or nothing per
    ///    request of at most 100). Recorded as pending adds of `profile` only inside the switch (step 4), so its first sync's
    ///    full-list reconciliation does not read a moved show the server lacks as deleted elsewhere, and a move that fails or is
    ///    killed before the switch leaves that profile's pending adds as they were.
    /// 2. The history (`uploadMovedHistory`): stamped, versionless `POST /playback/sync`, only what the server lacks.
    /// 3. Every read the switch needs (the hidden and starred episodes to hand over), still before the switch.
    /// 4. The running sync is cancelled, then one publication switches: it re-checks the refusals (the source profile and
    ///    the target unchanged, not cancelled, the sync gate) before its first write, then writes the target's library and its
    ///    pending adds, activates the target, files the hidden and starred episodes under it and reloads the library, with no
    ///    await.
    ///
    /// Refusals (the gate, the target, the client's owner for the target) are checked before anything is sent. Once the
    /// publication has run, the move has switched and never throws: nothing after it can fail or be skipped.
    ///
    /// The source profile, its library, its action map, its outboxes, its baselines and its server are never written: the
    /// history is read from the action map and sent with the client's own calls, not through `EpisodeActionSyncService`'s
    /// upload, which would retire the source profile's pending outbox entries. Does not sync: the caller runs `refreshAndSync`.
    /// - Returns: how many subscriptions were uploaded.
    /// - Throws: `SyncUnlockError.locked`, `PromotionError.profileNotFound`, `.uploadPending` (403 account pending),
    ///   `.uploadFailed`, `CancellationError`.
    func moveLibraryToYourPods(profile: ServerProfile, client: YourPodsProClient,
                               defaults: UserDefaults = .standard) async throws -> Int {
        // The promotions' backstop: `setSyncClient` would refuse this client after the upload and leave a half switch, so a
        // locked device sends nothing.
        if let admission = syncAdmission, !admission.admits(client) {
            logger.info("⟦unlock⟧ library move refused: sync locked")
            throw SyncUnlockError.locked
        }
        try Task.checkCancellation()
        let source = discoveryProfileBinding
        guard let sourceID = source.id,
              let saved = ServerProfile.loadSaved(from: defaults).first(where: { $0.id == profile.id }), saved == profile,
              profile.profileType == .yourpodsPro, !profile.isLocal, profile.id != sourceID else {
            logger.error("⟦setup⟧ library move refused: \(profile.id, privacy: .public) is not a saved, inactive YourPods profile, or no profile is active")
            throw PromotionError.profileNotFound
        }
        // A client that resolves no discovery owner for the target (another server) would publish no lease: the switch
        // would run and leave the move nothing to continue on.
        guard discoveryOwnerForBinding(profile: profile, activeProfileID: profile.id, client: client) != nil else {
            logger.error("⟦setup⟧ library move refused: the client does not talk to \(profile.id, privacy: .public)'s server")
            throw PromotionError.profileNotFound
        }
        // Before the switch the move belongs to the profile that was active when it began, and to the target as it was saved.
        let isStillCurrent: @MainActor () -> Bool = { [weak self] in
            guard let self, !Task.isCancelled else { return false }
            let binding = self.discoveryProfileBinding
            return binding.id == sourceID && binding.key == source.key
                && ServerProfile.loadSaved(from: defaults).first(where: { $0.id == profile.id }) == profile
        }
        let urls = subscriptionUrls(for: sourceID).sorted()

        if !urls.isEmpty {
            do {
                _ = try await client.pushSubscriptions(add: urls, remove: [], deviceId: profile.deviceId)
            } catch {
                throw moveUploadError(error, isStillCurrent: isStillCurrent)
            }
            guard isStillCurrent() else { throw CancellationError() }
            logger.info("⟦setup⟧ library move uploaded \(urls.count) subscription(s)")
        }
        try await uploadMovedHistory(using: client, library: Set(urls), isStillCurrent: isStillCurrent)
        guard isStillCurrent() else { throw CancellationError() }
        let handover = await hiddenAndStarredHandover(inLibrary: Set(urls))
        guard isStillCurrent() else { throw CancellationError() }
        // The gate again, now and inside the publication. Refused here, the publication never starts and the listener's
        // profile keeps its discovery lease; refused inside it (a change while it waits), the lease is already closed.
        if let admission = syncAdmission, !admission.admits(client) {
            logger.info("⟦unlock⟧ library move stopped before the switch: sync locked")
            throw SyncUnlockError.locked
        }

        // After both uploads, before the switch: the source profile's sync runs on through the uploads.
        cancelActiveSync()
        // A refusal inside the publication (the checks below, or a cancellation while it waits) closed the listener's
        // discovery lease; the coordinator puts that same lease back before the refusal is rethrown, unless a newer
        // publication has superseded this one. The move never starts a publication of its own for that.
        let publishedLease = try await withDiscoveryBindingPublication(profile: profile, activeProfileID: profile.id,
                                                                       client: client, restoringLeaseOnRefusal: true) {
            guard isStillCurrent() else {
                logger.info("⟦setup⟧ library move stopped before the switch: the active profile or the target changed")
                throw CancellationError()
            }
            // `setSyncClient` would refuse a client the gate no longer admits and pause, after the profile was switched.
            if let admission = syncAdmission, !admission.admits(client) {
                logger.info("⟦unlock⟧ library move stopped before the switch: sync locked")
                throw SyncUnlockError.locked
            }
            saveSubscriptionUrls(subscriptionUrls(for: profile.id).union(urls), for: profile.id)
            // Filed only now that both uploads went up, so a failed or killed move leaves them unfiled.
            addPendingSubscriptionAdds(urls, forProfileId: profile.id)
            activatePromotedProfile(profile, client: client)
            if !urls.isEmpty { recordHiddenAndStarredHandover(handover) }
            loadSubscriptions()
        }
        if publishedLease == nil {
            logger.error("⟦setup⟧ library move switched to \(profile.id, privacy: .public) but published no discovery lease")
        }
        logger.info("⟦setup⟧ library move switched to \(profile.id, privacy: .public)")
        return urls.count
    }

    /// A failed move request as the move reports it: cancelled (or no longer current), pending, or failed.
    private func moveUploadError(_ error: Error, isStillCurrent: @MainActor () -> Bool) -> Error {
        if error.isCancellationError || !isStillCurrent() {
            logger.info("⟦setup⟧ library move stopped: cancelled, or the active profile or the target changed")
            return CancellationError()
        }
        logger.error("⟦setup⟧ library move upload failed: \(error.localizedDescription, privacy: .public)")
        if let proError = error as? YourPodsProError, proError == .accountLocked { return PromotionError.uploadPending }
        return PromotionError.uploadFailed(error.localizedDescription)
    }

    /// The moved library's listening history, before the switch: every stamped play of the action map for a show of `library`
    /// that the server lacks, oldest first, as versionless `POST /playback/sync` items (`syncPlaybackBatch`, the completion drain's call) in chunks
    /// Force Push would send (`EpisodeActionSyncService.uploadChunks`).
    ///
    /// - The pre-read (`serverEpisodeEventTimes`) leaves out an action no newer than its episode's row: event time decides,
    ///   and an old end-of-episode position must not jump a re-listen on another device to the end.
    /// - `clientUpdatedAt` is the action's own stamp, encoded by the same type and encoder as Force Push. An action with no
    ///   stamp is left out: no stamp is invented, and an unstamped item would read as a gPodder write.
    /// - `completed: true` exactly for an episode this device holds as played in a show of `library`, at the position the
    ///   action holds (a hand-marked one at 0 included); the key is absent otherwise, never `false`.
    /// - An item has landed only when `accepted[]` names its episode URL. The ones it does not name, a missing
    ///   `accepted[]` or an unreadable answer included, are sent again up to `moveHistoryResends` times; then the move fails.
    /// - Nothing of `EpisodeActionSyncService` is written: not the outbox, the baselines or the completion outbox.
    private func uploadMovedHistory(using client: YourPodsProClient, library: Set<String>,
                                    isStillCurrent: @MainActor () -> Bool) async throws {
        // Case-insensitive: Nextcloud's gpoddersync answers `PLAY`, and the pull files its copy of this device's own play
        // over the local row (a moved Nextcloud library once carried no history).
        let allPlays = allEpisodeActions().filter { $0.action.lowercased() == "play" && !$0.episode.isEmpty }
        // Only the library being moved: a pull holds the account's whole history, shows the listener no longer follows and
        // plays made in other apps included. Matched by the feed URL as the move holds it, like `playedEpisodes(inFeeds:)`.
        let plays = allPlays.filter { library.contains($0.podcast) }
        if plays.count < allPlays.count {
            syncLogger.debug("⟦setup⟧ library move: \(allPlays.count - plays.count) play(s) of shows outside the moved library — not sent")
        }
        let stamped = plays.filter { $0.timestamp > 0 }
        guard let played = await syncStore.playedEpisodes(inFeeds: library) else {
            throw PromotionError.uploadFailed(YourPodsProError.invalidResponse.localizedDescription)
        }
        guard isStillCurrent() else { throw CancellationError() }
        let playedByAudio = Set(played.compactMap { row in row.audioUrl.map { "\(row.podcastUrl)|\($0)" } })
        let playedByGuid = Set(played.map { "\($0.podcastUrl)|\($0.guid)" })
        func isPlayed(_ action: EpisodeAction) -> Bool {
            playedByAudio.contains("\(action.podcast)|\(action.episode)")
                || action.guid.map { playedByGuid.contains("\(action.podcast)|\($0)") } == true
        }
        let stampedByAudio = Set(stamped.map { "\($0.podcast)|\($0.episode)" })
        let stampedByGuid = Set(stamped.compactMap { action in action.guid.map { "\(action.podcast)|\($0)" } })
        let unstampedPlayed = played.filter { row in
            !stampedByGuid.contains("\(row.podcastUrl)|\(row.guid)")
                && row.audioUrl.map { stampedByAudio.contains("\(row.podcastUrl)|\($0)") } != true
        }.count
        if unstampedPlayed > 0 {
            logger.info("⟦setup⟧ library move: \(unstampedPlayed) played episode(s) have no stamped play — not sent")
        }
        guard !stamped.isEmpty else { return }

        let serverTimes: [String: Int]
        do {
            serverTimes = try await client.serverEpisodeEventTimes()
        } catch {
            throw moveUploadError(error, isStillCurrent: isStillCurrent)
        }
        guard isStillCurrent() else { throw CancellationError() }
        var pending = stamped
            .filter { action in serverTimes[action.episode].map { action.timestamp > $0 } ?? true }
            .sorted { ($0.timestamp, $0.episode) < ($1.timestamp, $1.episode) }
        let skipped = stamped.count - pending.count
        if skipped > 0 { logger.info("⟦setup⟧ library move: \(skipped) play(s) already on the server or older than its row") }

        func item(_ action: EpisodeAction) -> ProPlaybackSyncRequest {
            ProPlaybackSyncRequest(
                podcastUrl: action.podcast, episodeUrl: action.episode, episodeGuid: action.guid,
                positionSec: Double(action.position ?? 0), durationSec: action.total.map { Double($0) },
                nowPlaying: nil, completed: isPlayed(action) ? true : nil, deviceId: action.device,
                clientUpdatedAt: Date(timeIntervalSince1970: TimeInterval(action.timestamp)), baseVersion: nil)
        }
        var landed = 0
        for attempt in 0...Self.moveHistoryResends where !pending.isEmpty {
            if attempt > 0 {
                logger.info("⟦setup⟧ library move: sending \(pending.count) unacknowledged play(s) again (\(attempt) of \(Self.moveHistoryResends))")
            }
            var unacknowledged: [EpisodeAction] = []
            for chunk in EpisodeActionSyncService.uploadChunks(pending) {
                guard isStillCurrent() else { throw CancellationError() }
                let response: ProPlaybackSyncResponse?
                do {
                    response = try await client.syncPlaybackBatch(chunk.map(item))
                } catch {
                    throw moveUploadError(error, isStillCurrent: isStillCurrent)
                }
                guard isStillCurrent() else { throw CancellationError() }
                let accepted = Set(response?.accepted.map(\.episodeUrl) ?? [])
                let missing = chunk.filter { !accepted.contains($0.episode) }
                landed += chunk.count - missing.count
                unacknowledged += missing
            }
            pending = unacknowledged
        }
        guard pending.isEmpty else {
            logger.error("⟦setup⟧ library move: \(pending.count) play(s) never acknowledged — nothing switched")
            throw PromotionError.uploadFailed(YourPodsProError.invalidResponse.localizedDescription)
        }
        logger.info("⟦setup⟧ library move uploaded \(landed) play(s) with their own stamps")
    }

    /// The library the listener is looking at goes with them. Unions the active profile's set into `targetID`'s
    /// and records as pending adds of `targetID` exactly the URLs it did not already hold. Sends nothing.
    /// - Returns: how many URLs were added to the target's set.
    @discardableResult func carryLibrary(toProfile targetID: String, defaults: UserDefaults = .standard) -> Int {
        guard let sourceID = activeProfileId, sourceID != targetID else {
            logger.info("⟦setup⟧ carryLibrary: no active profile other than \(targetID, privacy: .public) — nothing carried")
            return 0
        }
        let held = subscriptionUrls(for: targetID)
        let added = subscriptionUrls(for: sourceID).subtracting(held)
        guard !added.isEmpty else { return 0 }
        saveSubscriptionUrls(held.union(added), for: targetID)
        addPendingSubscriptionAdds(Array(added), forProfileId: targetID)
        logger.info("⟦setup⟧ carried \(added.count) show(s) to \(targetID, privacy: .public)")
        return added.count
    }

    /// Errors specific to Vault → sync promotion.
    enum PromotionError: LocalizedError, Equatable {
        case profileNotFound
        /// The profile was converted and wired, and uploading the library failed. Running the promotion again finds the
        /// profile by id and retries the upload; nothing local was removed.
        case uploadFailed(String)
        /// Like `uploadFailed`, but the server answered `403 account pending`: it has not yet heard of the Pro purchase
        /// that made this account. Trying again once its webhook lands works.
        case uploadPending

        var errorDescription: String? {
            switch self {
            case .profileNotFound:
                return "Profile not found. Please restart the app and try again."
            case .uploadFailed(let detail):
                return AccountErrorCopy.migrationFailed(detail)
            case .uploadPending:
                return AccountErrorCopy.purchaseStillConfirming
            }
        }
    }
    
    // MARK: - Download Cleanup
    
    /// The cleanup policy for one download.
    func downloadCleanupPolicy(forGuid guid: String, podcastUrl: String) -> DownloadCleanupPolicy {
        let perPodcast = subscriptions.first(where: { $0.url == podcastUrl })?.effectiveSettings.downloadCleanupPolicy
        return DownloadCleanupResolver.policy(
            perPodcast: perPodcast,
            captured: downloadManager?.record(for: guid)?.capturedCleanupPolicy,
            global: settingsManager?.defaultDownloadCleanupPolicy ?? .oncePlayed)
    }

    /// The episodes of `podcast` that are on disk. Returns before touching `podcast.episodes` when nothing is
    /// downloaded, so a user with no downloads never faults the relationship on the main actor.
    private func downloadedEpisodes(of podcast: Podcast) -> [Episode] {
        guard let downloadManager, !downloadManager.downloadedFiles.isEmpty else { return [] }
        return podcast.episodes.filter { downloadManager.isDownloaded($0.guid) }
    }

    /// The GUIDs of `podcast`'s downloads that are in flight, waiting for Wi-Fi, paused or failed.
    ///
    /// A download's record names its show. One with no record, or a record with no show, is matched against
    /// the show's own episodes instead, and only then does this touch `podcast.episodes`: nothing is faulted
    /// when no download is pending, or when every pending download is attributed.
    private func pendingDownloadGuids(of podcast: Podcast) -> [String] {
        guard let downloadManager, !downloadManager.activeDownloads.isEmpty else { return [] }
        var guids: [String] = []
        var unattributed: [String] = []
        for guid in downloadManager.activeDownloads.keys {
            guard let podcastUrl = downloadManager.record(for: guid)?.podcastUrl, !podcastUrl.isEmpty else {
                unattributed.append(guid)
                continue
            }
            if podcastUrl == podcast.url { guids.append(guid) }
        }
        if !unattributed.isEmpty {
            let own = Set(podcast.episodes.map(\.guid))
            guids += unattributed.filter(own.contains)
        }
        return guids
    }

    /// How many of `podcast`'s episodes are on disk.
    func downloadedEpisodeCount(of podcast: Podcast) -> Int {
        downloadedEpisodes(of: podcast).count
    }

    /// Whether `podcast` has a download to keep or delete: a file on disk, or a transfer in flight, waiting or paused.
    /// Unsubscribing asks about it when it does.
    func hasDownloads(of podcast: Podcast) -> Bool {
        downloadedEpisodeCount(of: podcast) > 0 || !pendingDownloadGuids(of: podcast).isEmpty
    }

    /// Records or deletes the downloads of a show about to leave the library.
    /// Call it before the show's rows are deleted or it leaves `subscriptions`.
    ///
    /// `.keep` updates the manager's records mirror at once and persists them on its ordered write chain,
    /// so the records are in memory before the cascade delete and on disk a moment after it. A download
    /// still in flight keeps running and carries the show's policy on its record, so it lands under that policy.
    /// `.delete` enqueues one store transaction per GUID: the files are gone when `waitForSettledOperations()`
    /// returns, not when this does. A download still in flight is cancelled, with its record.
    func settleDownloads(of podcast: Podcast, disposition: UnsubscribeDownloads) {
        guard let downloadManager else { return }
        let downloaded = downloadedEpisodes(of: podcast)
        let pending = pendingDownloadGuids(of: podcast)
        guard !downloaded.isEmpty || !pending.isEmpty else { return }
        switch disposition {
        case .keep:
            let captured = podcast.effectiveSettings.downloadCleanupPolicy
            let downloadedGuids = Set(downloaded.map(\.guid))
            var kept = downloaded.map { episode -> DownloadRecord in
                var record = downloadManager.record(for: episode.guid) ?? DownloadRecord(episode: episode)
                record.capturedCleanupPolicy = captured
                return record
            }
            // A transfer with no record keeps running unnamed, as before: only a record can carry a policy.
            kept += pending.filter { !downloadedGuids.contains($0) }.compactMap { guid -> DownloadRecord? in
                guard var record = downloadManager.record(for: guid) else { return nil }
                record.capturedCleanupPolicy = captured
                return record
            }
            downloadManager.setRecords(kept)
            logger.info("Kept \(downloaded.count) download(s) and \(pending.count) pending download(s) of \(podcast.url) as Not Subscribed")
        case .delete:
            // `deleteDownloads` tears a transfer down with its file, so a replacement in flight is covered.
            let downloadedGuids = Set(downloaded.map(\.guid))
            downloadManager.deleteDownloads(guids: downloadedGuids)
            for guid in pending where !downloadedGuids.contains(guid) { downloadManager.cancelDownload(guid: guid) }
            logger.info("Deleted \(downloaded.count) download(s) and cancelled \(pending.count) pending download(s) of \(podcast.url) on unsubscribe")
        }
    }

    /// Delete or schedule deletion of the episode's download based on the cleanup policy. A download still in flight
    /// is marked instead (`DownloadManager.notePlayedBeforeLanding`), and the policy applies when the file lands.
    private func handleDownloadCleanup(for episodeGuid: String, podcastUrl: String) {
        guard let downloadManager else { return }
        // Before launch repair has run nothing is "downloaded" yet, so a play that arrives then (an episode finished
        // on the Watch while the app was dead) would find nothing to clean and never be cleaned. It waits for
        // readiness and re-checks the library then, as a download that lands after a play does.
        guard downloadManager.isReady else {
            logger.debug("Download cleanup for \(episodeGuid) waits for the download manager")
            downloadManager.whenReady { [weak self] _ in
                self?.applyCleanupToLandedDownload(guid: episodeGuid, podcastUrl: podcastUrl)
            }
            return
        }
        guard downloadManager.isDownloaded(episodeGuid) else {
            // Not on disk yet: if it is on its way, the policy applies when it lands.
            downloadManager.notePlayedBeforeLanding(guid: episodeGuid)
            return
        }
        
        let policy = downloadCleanupPolicy(forGuid: episodeGuid, podcastUrl: podcastUrl)
        
        switch policy {
        case .oncePlayed:
            downloadManager.deleteDownload(guid: episodeGuid)
            logger.info("Deleted download after play: \(episodeGuid)")
        case .afterOneWeek, .afterOneMonth:
            // Record the policy alongside the date: the sweep re-resolves it later, and
            // that resolution silently degrades to the global default once the podcast
            // is unsubscribed or the episode row is pruned.
            downloadManager.markPlayed(guid: episodeGuid, policy: policy)
            logger.info("Marked download for deferred cleanup: \(episodeGuid) (\(policy.rawValue))")
        case .never:
            break
        }
    }
    
    /// Applies the cleanup policy to a download that has just landed for an episode played while it was in flight.
    /// The library has the last word: an episode marked unplayed again since keeps its download.
    private func applyCleanupToLandedDownload(guid: String, podcastUrl: String) {
        let rows = episodes(withGuids: [guid])
        guard rows.allSatisfy(\.isPlayed) else {
            logger.info("Landed download kept: the episode was marked unplayed again: \(guid)")
            return
        }
        handleDownloadCleanup(for: guid, podcastUrl: podcastUrl)
    }

    // MARK: - Subscriptions
    
    /// Snapshot already-loaded feed state; credential presence is resolved by the
    /// audio manager off-main, with no Episode fetch or dependency on a local twin.
    private func refreshFeedPrivacy() {
        guard let audio = playerManager?.audioManager else { return }
        audio.rehydrateFeedPrivacy(subscriptions: Self.feedPrivacyMap(subscriptions),
                                   binding: activeProfileId ?? "vault")
    }

    /// Feed URL -> "private?" from what the library itself knows: the stored auth signals and the URL.
    /// `FeedURLPrivacy`: a feed whose secret is in the URL path is private even with no stored credential
    /// and `requiresAuth` off (OPML import, gPodder sync, "Authentication Required" switched off).
    static func feedPrivacyMap(_ subscriptions: [Podcast]) -> [String: Bool] {
        var privacyByFeed: [String: Bool] = [:]
        for podcast in subscriptions {
            privacyByFeed[podcast.url] = (privacyByFeed[podcast.url] ?? false)
                || podcast.requiresAuth || podcast.feedUsername != nil
                || FeedURLPrivacy.carriesSecret(podcast.url)
        }
        return privacyByFeed
    }

    func loadSubscriptions() {
        // The feed-privacy snapshot goes out once, from `subscriptions.didSet`, on every path that assigns the
        // list. The paths that do not (the mid-sync "keep the cached library" returns, a failed fetch) change
        // nothing the snapshot reads, so they send none.
        do {
            let descriptor = FetchDescriptor<Podcast>(sortBy: [SortDescriptor(\.sortOrder)])
            let allPodcasts = try modelContext.fetch(descriptor)
            
            // Filter by active profile's subscription set
            if let profileId = activeProfileId {
                let profileUrls = subscriptionUrls(for: profileId)
                if profileUrls.isEmpty {
                    // Adopt all existing podcasts when profile URLs are empty.
                    // This handles both first-profile migration AND recovery when
                    // UserDefaults keys are cleared (e.g., app update edge cases).
                    // The sync cycle will correct the profile URL set on its next run.
                    if !allPodcasts.isEmpty {
                        let allUrls = Set(allPodcasts.map(\.url))
                        saveSubscriptionUrls(allUrls, for: profileId)
                        subscriptions = allPodcasts
                        logger.info("Adopted \(allPodcasts.count) podcast(s) for profile \(profileId) (recovery/migration)")
                    } else {
                        // Guard: don't blank the library mid-sync — keep current cached state
                        if isSyncing && !subscriptions.isEmpty {
                            logger.debug("loadSubscriptions: preserving \(self.subscriptions.count) cached podcasts during sync (store empty, profileUrls empty)")
                            return
                        }
                        subscriptions = []
                    }
                } else {
                    let filtered = allPodcasts.filter { profileUrls.contains($0.url) }
                    
                    // Re-adoption safety net: if the profile URL set is non-empty
                    // but no podcasts match (stale/drifted URLs), re-adopt all store
                    // podcasts instead of showing an empty library. This prevents the
                    // "library disappears on launch" bug caused by URL drift.
                    if filtered.isEmpty && !allPodcasts.isEmpty {
                        let allUrls = Set(allPodcasts.map(\.url))
                        saveSubscriptionUrls(allUrls, for: profileId)
                        subscriptions = allPodcasts
                        logger.warning("Re-adopted \(allPodcasts.count) podcast(s) — profile URL filter returned zero results (stale URLs)")
                    } else if filtered.isEmpty && allPodcasts.isEmpty {
                        // Guard: don't blank the library mid-sync — keep current cached state
                        if isSyncing && !subscriptions.isEmpty {
                            logger.debug("loadSubscriptions: preserving \(self.subscriptions.count) cached podcasts during sync (store empty)")
                            return
                        }
                        subscriptions = filtered
                    } else {
                        subscriptions = filtered
                    }
                }
            } else {
                // No active profile — show empty
                subscriptions = []
            }
        } catch {
            logger.error("Failed to load subscriptions: \(error.localizedDescription)")
        }
    }
    
    /// The whole custom order after a drag inside `visible`, which is some subset of `full` (the Downloaded or
    /// Unplayed chip, a title search) shown in `full`'s relative order.
    ///
    /// The moved subset goes back into the positions it occupied in the full list, so every podcast outside the
    /// filter keeps its place and the hand-built order survives clearing the filter. Renumbering only the subset
    /// from 0 gave it the same `sortOrder` values as podcasts outside the filter, and the tie broke arbitrarily.
    /// Pure, over feed URLs, so the arithmetic is unit-tested without a store.
    ///
    /// - Parameters:
    ///   - full: every subscription's URL in the full custom order.
    ///   - visible: the URLs on screen, in display order.
    ///   - source: the dragged rows, as `IndexSet` offsets into `visible`.
    ///   - destination: the drop offset into `visible` (`Array.move(fromOffsets:toOffset:)` semantics).
    nonisolated static func reslottedOrder(full: [String], visible: [String], from source: IndexSet, to destination: Int) -> [String] {
        var working = visible
        working.move(fromOffsets: source, toOffset: destination)
        let inFull = Set(full)
        let visibleSet = Set(visible)
        let moved = working.filter { inFull.contains($0) }
        let slots = full.indices.filter { visibleSet.contains(full[$0]) }
        var result = full
        for (slot, url) in zip(slots, moved) { result[slot] = url }
        // A visible URL the full list does not hold cannot be slotted; keep it, last, rather than lose it.
        return result + working.filter { !inFull.contains($0) }
    }

    /// Reorder subscriptions — supports reordering within a filtered subset.
    ///
    /// `filteredList` is what the user sees, which may be a subset of the library (a filter chip, a title search).
    /// The whole custom order is renumbered `0..<n` with the moved subset re-slotted into the positions it held,
    /// never just the subset from 0 (see `reslottedOrder`).
    func reorderSubscriptions(from source: IndexSet, to destination: Int, filteredList: [Podcast]) {
        // The full custom order as the Library sorts it. Podcasts that share a `sortOrder` (left by drags made
        // inside a filter before this fix) keep their current relative order.
        let ordered = subscriptions.enumerated()
            .sorted { ($0.element.sortOrder, $0.offset) < ($1.element.sortOrder, $1.offset) }
            .map(\.element)
        let reslotted = Self.reslottedOrder(full: ordered.map(\.url), visible: filteredList.map(\.url),
                                            from: source, to: destination)
        var byUrl: [String: Podcast] = [:]
        for podcast in ordered + filteredList where byUrl[podcast.url] == nil { byUrl[podcast.url] = podcast }
        for (index, url) in reslotted.enumerated() {
            guard let podcast = byUrl[url], podcast.sortOrder != index else { continue }
            podcast.sortOrder = index
        }
        
        modelContext.safeSave()
        loadSubscriptions()
    }
    
    func addSubscription(url: String, username: String? = nil, password: String? = nil) async throws {
        // Check if already subscribed
        guard !subscriptions.contains(where: { $0.url == url }) else { return }
        let profileAtStart = activeProfileId

        // The server can never store an address this long, and a batched add carrying one would fail its
        // whole chunk on every sync. Refused before anything is fetched or marked pending.
        guard FeedURLLimit.isAcceptable(url) else {
            logger.error("Subscribe refused: the feed address is longer than \(FeedURLLimit.maxBytes) bytes")
            throw RSSError.invalidURL
        }

        // Every profile's library is a filter over one store of `Podcast` rows, so a row for this feed can exist without
        // being in `subscriptions`: another profile follows the show, or a sync disassociated it here. It is reused
        // with its episodes, history, settings and folder; inserting a second row duplicated all of them.
        let alreadyStored = await syncStore.hasPodcast(url: url)
        try requireSubscriptionProfile(profileAtStart)
        if alreadyStored {
            associateWithCurrentProfile(url: url)
            clearPendingSubscriptionRemoval(url)    // see the new-row branch below
            reconcileAfterBackgroundWrites()
            // A subscribe is a first add for this listener whatever the row's age: the cut-off moves to now and the
            // first-add sweep runs, as for a new row. With the old cut-off the next refresh auto-queued and
            // downloaded everything published since the row was first stored.
            if let podcast = libraryRow(url: url) {
                podcast.effectiveSettings.markedPlayedBefore = Date()
                // Credentials the listener typed are kept as for a new row: the password in the Keychain, the row
                // marked protected. None given leaves whatever the row already has.
                if let username, let password {
                    KeychainHelper.shared.saveFeedCredentials(username: username, password: password, forPodcastUrl: url)
                    podcast.requiresAuth = true
                    podcast.feedUsername = username
                }
                if !modelContext.safeSave() {
                    logger.error("Subscribe: a stored show's cut-off or credentials couldn't be saved: \(url)")
                }
                if settingsManager?.autoHideOldEpisodes == true {
                    autoHideOldEpisodes(for: podcast, keepRecent: settingsManager?.autoHideKeepRecentCount ?? 3)
                }
            } else {
                logger.error("Subscribe: a stored show wasn't found after the library reloaded; its cut-off and auto-hide sweep were skipped")
            }
            addPendingSubscriptionAdd(url)
            await pushSubscriptionAdd(url, forProfileId: profileAtStart ?? "global")
            logger.info("Subscribed to a show the store already holds: \(url)")
            return
        }

        // Build auth header if credentials provided
        var authHeader: String? = nil
        if let username, let password {
            let combined = "\(username):\(password)"
            let encoded = Data(combined.utf8).base64EncodedString()
            authHeader = "Basic \(encoded)"
        }
        
        // Subscribing means this app holds no episodes for this feed, so the fetch has
        // to be unconditional — whatever a previous subscription left behind describes
        // content that is no longer in the store.
        //
        // Validators outlive the process now. Without this drop, re-subscribing to a
        // podcast the user had removed answers 304, `fetchFeed` returns nil, and the
        // subscribe fails outright on `emptyFeed` — for the 30 days until the entry
        // ages out. `removeSubscription` drops it too; this is the half that also
        // covers an entry left by a crash, a cancelled refresh, or another profile.
        await rssService.invalidateValidators(for: [url])
        try requireSubscriptionProfile(profileAtStart)

        // Fetch the feed to get metadata
        guard let (parsed, episodes) = try await rssService.fetchFeed(url: url, authHeader: authHeader) else {
            throw RSSError.emptyFeed // unconditional by construction above, so this is a real empty feed
        }
        
        try requireSubscriptionProfile(profileAtStart)

        // Inserted off the main actor through `SyncStore`, as the importer and the sync path do. It sets
        // `markedPlayedBefore` to now, so the back catalogue does not flood the queue.
        let payload = NewPodcastPayload(url: url, parsed: parsed, episodes: episodes, sortOrder: subscriptions.count,
                                        feedUsername: username)
        let inserted = await syncStore.persistNewPodcasts([payload]).contains(url)
        let stored = inserted ? true : await syncStore.hasPodcast(url: url)
        try requireSubscriptionProfile(profileAtStart)
        // A concurrent add can have inserted the row first. If neither add stored it, nothing joins the library.
        guard stored else {
            logger.error("Subscribe failed: the store declined the write for \(url)")
            throw StoreError.storeUnhealthy
        }

        if let username, let password {
            KeychainHelper.shared.saveFeedCredentials(username: username, password: password, forPodcastUrl: url)
        }

        associateWithCurrentProfile(url: url)
        // An unsubscribe the next sync has not yet confirmed left this address pending removal. Left there, that sync's
        // push-first step removed the show from the server after this add had landed.
        clearPendingSubscriptionRemoval(url)
        if inserted, activeProfileId != nil {
            joinInsertedPodcast(url: url)
        } else {
            reconcileAfterBackgroundWrites()
        }

        if inserted, let podcast = libraryRow(url: url) {
            fileNewPodcast(podcast)
        }

        // Track as pending add BEFORE pushing — survives network failures exactly
        // like pendingRemovals. syncSubscriptions will push this on the next cycle
        // and won't mistake it for a remote deletion.
        addPendingSubscriptionAdd(url)
        await pushSubscriptionAdd(url, forProfileId: profileAtStart ?? "global")

        logger.info("Subscribed to \(parsed.title) with \(episodes.count) episodes")

        // Auto-hide old episodes if enabled (first-add only)
        if inserted, activeProfileId == profileAtStart, settingsManager?.autoHideOldEpisodes == true {
            if let podcast = libraryRow(url: url) {
                autoHideOldEpisodes(for: podcast, keepRecent: settingsManager?.autoHideKeepRecentCount ?? 3)
            } else {
                logger.error("Subscribe: the new show wasn't found after the library reloaded; its auto-hide sweep was skipped")
            }
        }
    }

    private func requireSubscriptionProfile(_ profileId: String?) throws {
        try Task.checkCancellation()
        guard activeProfileId == profileId else {
            logger.info("Subscribe cancelled: the active profile changed while adding the show")
            throw CancellationError()
        }
    }

    /// The row for `url` once a subscribe has reloaded the library. With no active profile the library is empty, so
    /// the row is fetched: the first-add sweep ran then too.
    private func libraryRow(url: String) -> Podcast? {
        if let podcast = subscriptions.first(where: { $0.url == url }) { return podcast }
        var descriptor = FetchDescriptor<Podcast>(predicate: #Predicate { $0.url == url })
        descriptor.fetchLimit = 1
        return (try? modelContext.fetch(descriptor))?.first
    }

    /// Immediate push of a local add (best-effort: the pending add ensures a retry on the next sync if this fails).
    private func pushSubscriptionAdd(_ url: String, forProfileId profileId: String) async {
        guard let client = syncClient else { return }
        do {
            _ = try await client.pushSubscriptions(add: [url], remove: [], deviceId: deviceId)
            clearPendingSubscriptionAdd(url, forProfileId: profileId)
            logger.info("Pushed new subscription to server: \(url)")
        } catch {
            logger.error("Failed to push new subscription (will retry on next sync): \(error.localizedDescription)")
        }
    }

    // MARK: - Auto-Hide Old Episodes
    
    /// Hide all but the `keepRecent` most recent episodes for a podcast.
    /// Intended to be called once on first subscribe to avoid flooding the user
    /// with hundreds of back-catalog episodes.
    ///
    /// Whether the active profile's sync drains pending hide and star pushes. Only `ProSyncOrchestrator` does, and the
    /// factory picks it by profile type, so this reads the same thing. A pending entry recorded on any other profile is
    /// never sent or cleared, so only this one records them. Not tied to a wired client: a paused Pro profile keeps its
    /// pending pushes for when sync resumes.
    private var activeProfileDrainsPendingPushes: Bool {
        settingsManager?.activeProfile?.profileType == .yourpodsPro
    }

    /// Whether an un-complete this device could not send is kept for the next sync: the gate of the hide pushes
    /// (a Pro profile, with a client or paused), which is also what drains `pendingUncompletes_<profile>`. Only
    /// `ProSyncOrchestrator` drains that store, and `applyCompletedChanges` skips every guid in it, so an entry recorded on any
    /// other profile would never be sent and would block that episode's pulled completions until it expired.
    private var recordsOwedUncompletes: Bool {
        recordsPlayStateForUpload && activeProfileDrainsPendingPushes
    }

    /// Keeps an un-complete this device owes the server, stamped at the listener's act, until a live send or a sync's drain
    /// delivers it at that stamp. Recorded before any request, so one that fails, is never attempted (a paused profile) or is
    /// lost to a kill is as durable as one that lands.
    ///
    /// - Returns: whether it recorded. `false` for an episode with no audio URL, or when the active profile keeps no owed
    ///   un-completes (`recordsOwedUncompletes`).
    @discardableResult
    func recordOwedUncomplete(guid: String, podcastUrl: String, episodeUrl: String, stamp: Date) -> Bool {
        guard !episodeUrl.isEmpty else {
            logger.debug("Owed un-complete not recorded for \(guid, privacy: .public): no audio URL")
            return false
        }
        guard recordsOwedUncompletes else {
            logger.debug("Owed un-complete not recorded for \(guid, privacy: .public): the active profile does not drain it")
            return false
        }
        episodeActionSync.recordPendingUncomplete(guid: guid, .init(
            podcastUrl: podcastUrl, episodeUrl: episodeUrl, stamp: stamp,
            restoredPosition: nil, restoredTotal: nil, restoredTimestamp: nil))
        return true
    }

    /// Uses the existing hidden-episode infrastructure: `setHidden(guid:hidden:true)`
    /// marks each episode as played and adds it to the hidden set. Server sync
    /// is handled via `client.hideEpisodes()` for YourPods Pro users — pushed
    /// best-effort, durable: recorded pending before the network attempt and
    /// retried by the next sync's drain step if it fails.
    ///
    /// (This doc comment used to describe a push this method never actually
    /// made — every episode this sweep hid on first subscribe silently never
    /// reached the server. Fixed the behavior, not the comment, since the
    /// durable-pending-push infrastructure `hideEpisodes(_:)` now uses already
    /// covers this call site for free — mirrors `autoHideUnplayedEpisodes`,
    /// which already pushed correctly.)
    ///
    /// An import passes `pushToServer: false`: on a YourPods Pro profile the hides stay pending, and the end-of-import sync's drain sends them in chunks. Any other profile has no drain, so it records none, pushed or not.
    ///
    /// An import also passes `sparingListenerState: true`: an older episode the listener has started, played or
    /// starred is neither hidden nor recorded pending, on top of the newest `keepRecent`. See `listenerHasTouched(_:)`
    /// for where an import finds that out. The first-subscribe path leaves it off, like the web's Search subscribe.
    func autoHideOldEpisodes(for podcast: Podcast, keepRecent: Int, pushToServer: Bool = true, sparingListenerState: Bool = false) {
        // The keep count is a synced setting, so any client can write any integer. A
        // negative one passed the guard below and trapped in `dropFirst`.
        guard keepRecent >= 0 else {
            logger.warning("Auto-hide skipped for \(podcast.title): keep count \(keepRecent) is negative")
            return
        }
        let sorted = podcast.episodes.sorted(by: episodesByFeedOrder)

        guard sorted.count > keepRecent else { return }

        var toHide = Array(sorted.dropFirst(keepRecent))
        if sparingListenerState {
            let olderCount = toHide.count
            toHide.removeAll(where: listenerHasTouched)
            logger.info("Auto-hide spared \(olderCount - toHide.count) started, played or starred episode(s) for \(podcast.title)")
            guard !toHide.isEmpty else { return }
        }

        let changes = toHide.map { HiddenStateChange(guid: $0.guid, hidden: true) }
        // An import holds the hidden-set write and the watch announcement too, for the same 25 shows.
        episodeActionSync.applyHiddenChanges(changes, origin: .localUserAction, holdingWrite: !pushToServer)

        logger.info("Auto-hid \(toHide.count) old episodes for \(podcast.title), kept \(keepRecent) most recent")

        // Server push — see doc comment above.
        var requests: [ProHideEpisodeRequest] = []
        var guids: [String] = []
        var pending: [(guid: String, episodeUrl: String, podcastUrl: String?, hidden: Bool)] = []
        for ep in toHide {
            // The server drops an empty address from a batch and answers 400 "no valid episodes" when none is left,
            // so a pending record of a lone blank would be resent forever.
            // It is never recorded.
            if let podcastUrl = ep.podcastUrl, let audioUrl = ep.audioUrl,
               !audioUrl.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                requests.append(ProHideEpisodeRequest(episodeUrl: audioUrl, podcastUrl: podcastUrl))
                guids.append(ep.guid)
                pending.append((guid: ep.guid, episodeUrl: audioUrl, podcastUrl: podcastUrl, hidden: true))
            }
        }
        // One read and one write for the whole sweep: the pending map is decoded and encoded whole on every record, so
        // one call per episode is quadratic over an import. An import's sweeps are held and written every 25 shows,
        // since the map grows by each show's hides.
        if activeProfileDrainsPendingPushes {
            if pushToServer {
                episodeActionSync.recordPendingHiddenPushes(pending)
            } else {
                episodeActionSync.holdPendingHiddenPushes(pending)
            }
        }
        guard pushToServer, !requests.isEmpty else { return }
        Task {
            guard let client = syncClient else { return }
            do {
                try await client.hideEpisodes(requests)
                episodeActionSync.clearPendingHiddenPushes(guids: guids)
                syncLogger.info("Auto-hide (first subscribe) push: \(requests.count) episode(s) hidden on server")
            } catch {
                syncLogger.error("Auto-hide (first subscribe) push failed for \(requests.count) episode(s) — will retry next sync: \(error.localizedDescription)")
            }
        }
    }
    
    /// Whether the listener has started, played or starred `episode`, as far as this device knows. In-memory reads only.
    ///
    /// The episode's own fields are not enough at import time: `addImportedPodcast` runs the sweep on rows it has just
    /// created, so every `listenedSeconds` is 0 and every `isPlayed` is false, and nothing applies history to them. What the
    /// device knows of earlier listening is in the action map (filed under the GUID, or the audio URL when the show was not
    /// in the library to resolve against) and the stars. A `play` row counts only past position 0: that is the relisten
    /// marker a re-add records, and a `new` row says the episode is unplayed.
    private func listenerHasTouched(_ episode: Episode) -> Bool {
        if episode.listenedSeconds > 0 || episode.isPlayed || episodeActionSync.isFavorite(guid: episode.guid) {
            return true
        }
        // A star a pull filed before the show was in the library is keyed by the audio URL, and the re-key has not run yet:
        // an import inserts the show this moment, so this is exactly the case.
        if let audioUrl = episode.audioUrl, episodeActionSync.isFavorite(guid: audioUrl) { return true }
        guard let action = episodeActionSync.newestPlayStateAction(guid: episode.guid, audioUrl: episode.audioUrl),
              !action.isMarkUnplayed else { return false }
        return (action.position ?? 0) > 0
    }

    // MARK: - Centralized Hide/Unhide
    
    /// Toggle hidden state for an episode, locally (suspension-safe) + best-effort server push (Pro).
    ///
    /// The push is recorded pending BEFORE the network attempt, cleared
    /// only on a confirmed success, and retried by the next sync's drain step
    /// (`drainPendingHiddenAndFavoritePushes`) if it fails — previously a failed
    /// push here was simply gone, and the next `/playback/recent` delta could
    /// revert it (unhide-then-play).
    @discardableResult
    func toggleHidden(guid: String, podcastUrl: String?, audioUrl: String?) -> Task<Bool, Never> {
        guard episodeActionSync.isHidden(guid: guid) else {
            return beginListenerHide(guid: guid, podcastUrl: podcastUrl, audioUrl: audioUrl, episode: nil)
        }
        let saved = setHiddenFromDevice(guid: guid, podcastUrl: podcastUrl, audioUrl: audioUrl, hidden: false)
        return Task { @MainActor in saved }
    }

    /// Hide or unhide an episode on this device's say-so: apply locally, record the push pending on a YourPods
    /// profile, then push best-effort. The one write behind the hide/unhide row action and Archive on Complete,
    /// so the two cannot disagree about what a device-originated hide records.
    @discardableResult
    private func setHiddenFromDevice(guid: String, podcastUrl: String?, audioUrl: String?, hidden newHidden: Bool,
                                     lease: EpisodeDiscoveryLease? = nil) -> Bool {
        let saved = episodeActionSync.applyHiddenChanges([
            HiddenStateChange(guid: guid, hidden: newHidden)
        ], origin: .localUserAction)
        guard let podcastUrl, let audioUrl else {
            syncLogger.debug("Hidden-state push skipped for \(guid): no podcast or audio URL — the change stays local")
            return saved
        }
        if activeProfileDrainsPendingPushes {
            episodeActionSync.recordPendingHiddenPush(guid: guid, episodeUrl: audioUrl, podcastUrl: podcastUrl, hidden: newHidden)
        }
        // Sync to server (fire-and-forget) — immediate best-effort attempt; the
        // pending record above is what makes a failure here recoverable.
        guard let client = syncClient else { return saved }
        Task {
            guard lease == nil || captureDiscoveryLease() == lease else { return }
            do {
                if newHidden {
                    try await client.hideEpisodes([ProHideEpisodeRequest(episodeUrl: audioUrl, podcastUrl: podcastUrl)])
                } else {
                    try await client.unhideEpisode(episodeUrl: audioUrl)
                }
                guard lease == nil || captureDiscoveryLease() == lease else { return }
                episodeActionSync.clearPendingHiddenPush(guid: guid)
            } catch {
                // Not lost: pending record above survives for the next sync's drain.
                syncLogger.error("Hide/unhide push failed for \(audioUrl) — will retry next sync: \(error.localizedDescription)")
            }
        }
        return saved
    }
    
    /// Toggle hidden state for a single episode.
    /// Handles both local state and server sync.
    @discardableResult
    func toggleHidden(episode: Episode) -> Task<Bool, Never> {
        guard episodeActionSync.isHidden(guid: episode.guid) else {
            return beginListenerHide(guid: episode.guid, podcastUrl: episode.podcastUrl,
                                     audioUrl: episode.audioUrl, episode: episode)
        }
        let saved = setHiddenFromDevice(guid: episode.guid, podcastUrl: episode.podcastUrl,
                                        audioUrl: episode.audioUrl, hidden: false)
        return Task { @MainActor in saved }
    }

    private func beginListenerHide(guid: String, podcastUrl: String?, audioUrl: String?,
                                   episode: Episode?) -> Task<Bool, Never> {
        guard let podcastUrl, let lease = captureDiscoveryLease() else { return Task { @MainActor in false } }
        let target = EpisodeDiscoveryTarget(episodeID: episode?.modelContext == nil ? nil : episode?.persistentModelID,
                                            feedURL: podcastUrl, episodeGUID: guid, audioURL: audioUrl)
        return Task { @MainActor [weak self] in
            guard let self, !Task.isCancelled,
                  await self.suppressDiscoveryForListener([target], reflectingIn: episode.map { [$0] } ?? [], lease: lease),
                  !Task.isCancelled, self.captureDiscoveryLease() == lease else { return false }
            if let episode {
                guard episode.guid == guid, episode.podcastUrl == podcastUrl, episode.audioUrl == audioUrl else { return false }
            }
            return self.setHiddenFromDevice(guid: guid, podcastUrl: podcastUrl, audioUrl: audioUrl, hidden: true,
                                            lease: lease)
        }
    }

    // MARK: - Archive on Complete

    /// Whether an episode of this show is hidden when it finishes naturally: the show's own
    /// `archiveOnComplete` override, else the global default. A show outside the library has no
    /// override, so the global applies; with no `SettingsManager` there is no default to ask, so the
    /// answer is off. (The web player ignores the global default. Noted for the server side.)
    func archivesOnComplete(podcastUrl: String) -> Bool {
        let settings = subscriptions.first(where: { $0.url == podcastUrl })?.effectiveSettings ?? PodcastSettings()
        return settings.resolvedArchiveOnComplete(globalDefault: settingsManager?.defaultArchiveOnComplete)
    }

    /// Hide an episode that has just finished naturally (it ran out, or Skip Outro skipped its outro), when
    /// Archive on Complete is on for its show.
    ///
    /// A hide and nothing else: the completion that came first marked it played (and pushed it), and a
    /// natural completion seats an action-map entry, so the archived row is never mistaken for a forged
    /// play (`HiddenPlayedRepair`). An episode that is already hidden is left alone: this is not a toggle,
    /// and a second write would only re-push what the server has.
    func archiveOnCompletionIfEnabled(podcastUrl: String, episodeGuid: String, audioUrl: String) {
        guard archivesOnComplete(podcastUrl: podcastUrl), !episodeActionSync.isHidden(guid: episodeGuid) else { return }
        setHiddenFromDevice(guid: episodeGuid, podcastUrl: podcastUrl, audioUrl: audioUrl, hidden: true)
        logger.info("⟦ARCHIVE⟧ hid \(episodeGuid, privacy: .public) on natural completion")
    }

    /// Star or unstar an episode.
    ///
    /// **Local-first, and unconditionally so.** Favoriting never blocks on the
    /// network and never fails visibly: the star is applied and persisted here,
    /// and propagation is a separate, best-effort concern. That is what lets the
    /// feature work for a Vault user with no account at all, and degrade to
    /// exactly the same local behaviour — rather than to an error state — for an
    /// account whose tier does not include favorites sync.
    ///
    /// The push is best-effort and its failure is never surfaced. Favorites sync
    /// is Pro-gated, so a non-Pro or lapsed account gets a 402 here on every
    /// star — that is the designed outcome, not an error: the local star stays
    /// set and simply does not propagate, which is the same behaviour a Vault
    /// user with no account gets.
    /// The push is recorded pending BEFORE the network attempt, cleared
    /// only on a confirmed success, and retried by the next sync's drain step
    /// if it fails — see `toggleHidden`'s doc comment for the full rationale.
    ///
    /// A star remembers the episode's metadata so Favorites can still
    /// draw it if the `Episode` row later disappears.
    func toggleFavorite(episode: Episode) {
        let newFavorited = !episodeActionSync.isFavorite(guid: episode.guid)
        setFavoriteFromUser(
            guid: episode.guid,
            favorited: newFavorited,
            snapshot: newFavorited ? FavoriteEpisodeSnapshot(episode: episode) : nil,
            episodeUrl: episode.audioUrl,
            podcastUrl: episode.podcastUrl
        )
    }

    /// The user starred or unstarred `guid` on this device: apply locally, then push.
    /// Shared by the episode-row star, a fallback row's unstar and CarPlay's star, so all
    /// three record the pending push identically.
    private func setFavoriteFromUser(guid: String, favorited newFavorited: Bool,
                                     snapshot: FavoriteEpisodeSnapshot?,
                                     episodeUrl: String?, podcastUrl: String?) {
        episodeActionSync.applyFavoriteChanges([
            FavoriteStateChange(guid: guid, favorited: newFavorited, snapshot: snapshot)
        ], origin: .localUserAction)

        // The server keys a star by audio URL, and a star needs its feed URL too. An
        // unstar needs only the audio URL — `/unfavorite` ignores `podcastUrl`.
        let feedUrl = podcastUrl.flatMap { $0.isEmpty ? nil : $0 }
        guard let audioUrl = episodeUrl.flatMap({ $0.isEmpty ? nil : $0 }),
              feedUrl != nil || !newFavorited else {
            syncLogger.debug("Favorite push skipped for \(guid): no podcast or audio URL — the change stays local")
            return
        }
        if activeProfileDrainsPendingPushes {
            episodeActionSync.recordPendingFavoritePush(guid: guid, episodeUrl: audioUrl, podcastUrl: feedUrl, favorited: newFavorited)
        }

        // The star travels with what it remembers about its episode, read from the store the change was just
        // merged into: the same source the drain reads when it retries this push.
        let starSnapshot = episodeActionSync.favoriteSnapshot(guid: guid)

        // Sync to server (fire-and-forget), mirroring toggleHidden.
        Task {
            guard let client = syncClient else { return }
            do {
                if newFavorited, let feedUrl {
                    try await client.favoriteEpisodes([
                        ProFavoriteEpisodeRequest(episodeUrl: audioUrl, podcastUrl: feedUrl,
                                                  snapshot: starSnapshot, episodeGuid: guid)
                    ])
                } else {
                    try await client.unfavoriteEpisode(episodeUrl: audioUrl)
                }
                episodeActionSync.clearPendingFavoritePush(guid: guid)
            } catch let proError as YourPodsProError where proError.isSubscriptionRequired {
                // Expected non-Pro path, not a fault — clear rather than leave
                // pending, or a non-Pro account would accumulate an ever-growing
                // pending set the drain retries (and re-402s) every sync forever.
                episodeActionSync.clearPendingFavoritePush(guid: guid)
                syncLogger.debug("Favorite push gated (free tier) for \(audioUrl) — local star stays set")
            } catch {
                // Not lost: pending record above survives for the next sync's drain.
                syncLogger.error("Favorite push failed for \(audioUrl) — will retry next sync: \(error.localizedDescription)")
            }
        }
    }

    // MARK: - Favorites without a live Episode

    /// Unstar a favorite that has no `Episode` behind it — a fallback row in Favorites.
    ///
    /// Pushed by the audio URL the star remembers; a star the server keyed by URL IS its
    /// URL. A legacy star that remembers nothing stays a local unstar, exactly as
    /// `toggleFavorite(episode:)` treats an episode with no audio URL.
    func unfavoriteStored(guid: String) {
        let snapshot = episodeActionSync.favoriteSnapshot(guid: guid)
        let audioUrl = snapshot?.episodeUrl ?? (guid.contains("://") ? guid : nil)
        setFavoriteFromUser(guid: guid, favorited: false, snapshot: nil,
                            episodeUrl: audioUrl, podcastUrl: snapshot?.podcastUrl)
    }

    /// Star or unstar the playing item (CarPlay's star button). Uses the `Episode` row when
    /// one exists, so the result is identical to starring it from a list; otherwise — a
    /// fallback favorite, or a shared episode the user does not follow — stars the queue
    /// item itself, remembering what it carries.
    func toggleFavorite(queueItem item: QueueItem) {
        if let episode = episodes(withGuids: [item.id]).first,
           episode.modelContext != nil, !episode.isDeleted {
            toggleFavorite(episode: episode)
            return
        }
        guard !episodeActionSync.isFavorite(guid: item.id) else {
            unfavoriteStored(guid: item.id)
            return
        }
        let snapshot = FavoriteEpisodeSnapshot(
            title: item.title,
            podcastTitle: item.podcastTitle.isEmpty ? nil : item.podcastTitle,
            podcastUrl: item.podcastUrl.isEmpty ? nil : item.podcastUrl,
            artworkUrl: item.artworkUrl,
            episodeUrl: item.audioUrl,
            pubDate: item.pubDate,
            durationSeconds: item.durationSeconds
        )
        setFavoriteFromUser(guid: item.id, favorited: true, snapshot: snapshot,
                            episodeUrl: item.audioUrl, podcastUrl: item.podcastUrl)
    }

    /// The starred episodes that are in the library — the live half of Favorites.
    ///
    /// One bounded fetch of the starred GUIDs (`episodes(withGuids:)`), scoped to this
    /// profile's subscriptions the way `subscribedEpisode(guid:)` scopes, instead of the
    /// `subscriptions.flatMap { $0.episodes }` feed join this replaced — which faulted
    /// every `Episode` in the library on the main actor to find a handful of stars.
    func favoriteLibraryEpisodes() -> [Episode] {
        let guids = episodeActionSync.favoriteEpisodeGuids
        guard !guids.isEmpty else { return [] }
        let subscribed = Set(subscriptions
            .filter { $0.modelContext != nil && !$0.isDeleted }
            .map(\.persistentModelID))
        return episodes(withGuids: Array(guids)).filter { episode in
            // Reading a deleted model's persisted properties traps — same guard as
            // `subscribedEpisode(guid:)`.
            guard episode.modelContext != nil, !episode.isDeleted,
                  let podcast = episode.podcast, !podcast.isDeleted else { return false }
            return subscribed.contains(podcast.persistentModelID)
        }
    }

    /// The live rows for `guids` in this profile's subscribed shows, by guid: one bounded fetch (`episodes(withGuids:)`)
    /// instead of flattening every subscribed show's episodes on the main actor.
    ///
    /// Two subscribed shows can carry the same guid. `preferred`'s row wins when it has one; otherwise the row of the
    /// show that comes first in `subscriptions`, as the flattened first-wins map resolved it.
    /// - Parameter feedURL: when given, only that show's rows.
    private func subscribedEpisodesByGuid(_ guids: [String], inFeed feedURL: String? = nil,
                                          preferringFeed preferred: String? = nil) -> [String: Episode] {
        var rankByShow: [PersistentIdentifier: Int] = [:]
        for (index, podcast) in subscriptions.enumerated()
        where podcast.modelContext != nil && !podcast.isDeleted && rankByShow[podcast.persistentModelID] == nil {
            rankByShow[podcast.persistentModelID] = index
        }
        var best: [String: (rank: Int, episode: Episode)] = [:]
        for episode in episodes(withGuids: guids) {
            // Reading a deleted model's persisted properties traps — same guard as `favoriteLibraryEpisodes`.
            guard episode.modelContext != nil, !episode.isDeleted,
                  let podcast = episode.podcast, !podcast.isDeleted,
                  let index = rankByShow[podcast.persistentModelID] else { continue }
            if let feedURL, podcast.url != feedURL { continue }
            let rank = podcast.url == preferred ? -1 : index
            if let held = best[episode.guid], held.rank <= rank { continue }
            best[episode.guid] = (rank, episode)
        }
        return best.mapValues(\.episode)
    }

    /// Refresh every star's snapshot from its live `Episode`, where one exists.
    ///
    /// Runs at the start of every sync — BEFORE anything in it can delete an `Episode`
    /// (a server-driven unsubscribe cascade-deletes the show's rows) — and before a local
    /// unsubscribe deletes one. That is what protects stars made before snapshots existed.
    /// One bounded fetch of the starred GUIDs; nothing at all when there are no stars.
    func backfillFavoriteSnapshots() {
        let guids = episodeActionSync.favoriteEpisodeGuids
        guard !guids.isEmpty else { return }
        episodeActionSync.backfillFavoriteSnapshots(from: episodes(withGuids: Array(guids)))
    }

    /// Hide a batch of episodes.
    /// Handles both local state and server sync.
    ///
    /// Each push is recorded pending BEFORE the network attempt and
    /// retried by the next sync's drain step on failure — see `toggleHidden`.
    @discardableResult
    func hideEpisodes(_ episodes: [Episode]) -> Task<Bool, Never> {
        guard !episodes.isEmpty else { return Task { @MainActor in true } }
        guard let lease = captureDiscoveryLease() else { return Task { @MainActor in false } }
        let targets = episodes.map { episode in
            EpisodeDiscoveryTarget(episodeID: episode.persistentModelID, feedURL: episode.podcastUrl ?? "",
                                   episodeGUID: episode.guid, audioURL: episode.audioUrl)
        }
        return Task { @MainActor [weak self] in
            guard let self, !Task.isCancelled,
                  await self.suppressDiscoveryForListener(targets, reflectingIn: episodes, lease: lease),
                  !Task.isCancelled, self.captureDiscoveryLease() == lease else { return false }
            for (episode, target) in zip(episodes, targets) {
                guard episode.persistentModelID == target.episodeID, episode.guid == target.episodeGUID,
                      (episode.podcastUrl ?? "") == target.feedURL, episode.audioUrl == target.audioURL else { return false }
            }
            let prior = self.bulkActions.capturePriorState(episodes)
            let changes = episodes.map { HiddenStateChange(guid: $0.guid, hidden: true) }
            let saved = self.episodeActionSync.applyHiddenChanges(changes, origin: .localUserAction)
            if let podcast = episodes.first?.podcast { self.bulkActions.record(.hide, prior: prior, podcast: podcast) }

            var requests: [ProHideEpisodeRequest] = []
            var guids: [String] = []
            var pending: [(guid: String, episodeUrl: String, podcastUrl: String?, hidden: Bool)] = []
            for episode in episodes {
                if let podcastUrl = episode.podcastUrl, let audioUrl = episode.audioUrl {
                    requests.append(ProHideEpisodeRequest(episodeUrl: audioUrl, podcastUrl: podcastUrl))
                    guids.append(episode.guid)
                    pending.append((guid: episode.guid, episodeUrl: audioUrl, podcastUrl: podcastUrl, hidden: true))
                }
            }
            if self.activeProfileDrainsPendingPushes { self.episodeActionSync.recordPendingHiddenPushes(pending) }
            guard !requests.isEmpty, let client = self.syncClient else { return saved }
            Task {
                guard self.captureDiscoveryLease() == lease else { return }
                do {
                    try await client.hideEpisodes(requests)
                    guard self.captureDiscoveryLease() == lease else { return }
                    self.episodeActionSync.clearPendingHiddenPushes(guids: guids)
                } catch {
                    self.syncLogger.error("Hide push failed for \(requests.count) episode(s) — will retry next sync: \(error.localizedDescription)")
                }
            }
            return saved
        }
    }

    /// Unhide a batch of episodes, locally + best-effort server push.
    ///
    /// The mirror of `hideEpisodes`. It exists because there was no way back
    /// from a bulk hide at all: the only unhide affordance was per-episode, so
    /// a user who hid 357 episodes had 357 taps ahead of them.
    /// Each push is recorded pending BEFORE the network attempt and
    /// retried by the next sync's drain step on failure — a mid-batch failure
    /// here used to leave those rows `hidden=true` server-side with nothing
    /// tracking them, so the very next `/playback/recent` pull re-hid the
    /// episode out from under whoever was playing it.
    func unhideEpisodes(_ episodes: [Episode]) {
        guard !episodes.isEmpty else { return }
        let prior = bulkActions.capturePriorState(episodes)
        let changes = episodes.map { HiddenStateChange(guid: $0.guid, hidden: false) }
        episodeActionSync.applyHiddenChanges(changes, origin: .localUserAction)
        if let podcast = episodes.first?.podcast {
            bulkActions.record(.unhide, prior: prior, podcast: podcast)
        }

        var urls: [String] = []
        var guids: [String] = []
        var pending: [(guid: String, episodeUrl: String, podcastUrl: String?, hidden: Bool)] = []
        for ep in episodes {
            guard let audioUrl = ep.audioUrl else { continue }
            urls.append(audioUrl)
            guids.append(ep.guid)
            pending.append((guid: ep.guid, episodeUrl: audioUrl, podcastUrl: ep.podcastUrl, hidden: false))
        }
        // One read and one write for the batch, as in `hideEpisodes`.
        if activeProfileDrainsPendingPushes {
            episodeActionSync.recordPendingHiddenPushes(pending)
        }
        if urls.count < episodes.count {
            syncLogger.debug("Unhide push: \(episodes.count - urls.count) of \(episodes.count) episode(s) have no audio URL and stay local")
        }
        guard !urls.isEmpty else { return }

        Task {
            guard let client = syncClient else { return }
            do {
                // ONE request, mirroring `hideEpisodes`. This
                // looped the singular call until 2026-09-01, so "Unhide All
                // Episodes (665)" — the button that exists precisely because
                // unhiding hundreds by hand is unreasonable — made 665
                // sequential round trips. The client chunks for the server's
                // body cap; that is a transport concern and does not belong here.
                //
                // Best-effort is unchanged, but its granularity is not: one
                // failure now costs the whole batch its push instead of one
                // episode. That is the right trade — the local unhide is already
                // applied and correct, and the pending records above make
                // the next sync's drain step retry exactly what failed instead
                // of silently losing it.
                try await client.unhideEpisodes(urls)
                episodeActionSync.clearPendingHiddenPushes(guids: guids)
            } catch {
                syncLogger.error("Unhide push failed for \(urls.count) episode(s) — will retry next sync: \(error.localizedDescription)")
            }
        }
    }

    // MARK: - Episode Sort Order

    /// Persist a podcast's chosen episode order.
    ///
    /// The push is not made here: setting the override makes
    /// `PodcastSettings.hasOverrides` true, which is what
    /// `collectDirtyPodcastSettings` selects on, so the next Pro sync carries it
    /// with the rest of that podcast's Listening Profile.
    func setEpisodeSortOrder(_ order: EpisodeSortOrder, for podcast: Podcast) {
        guard podcast.effectiveSettings.episodeSortOrder != order else {
            logger.debug("Episode sort order for \(podcast.title) is already \(order.rawValue) — no write")
            return
        }
        podcast.effectiveSettings.episodeSortOrder = order
        modelContext.safeSave()
        logger.info("Episode sort order for \(podcast.title) set to \(order.rawValue)")
    }

    // MARK: - Undo

    /// The most recent reversible bulk action for a podcast, if any.
    func mostRecentBulkAction(for podcast: Podcast) -> BulkActionUndo? {
        bulkActions.undoStore.mostRecent(forPodcastUrl: podcast.url)
    }

    /// Reverse a bulk action, locally + best-effort server push.
    ///
    /// Undoing "Mark as Played" reverses what the bulk action did on the server (a versionless `syncPlayback` with `completed: false` does NOT un-complete, the merge is sticky-true).
    /// For each episode the action completed:
    ///  - (a) `POST /playback/uncomplete`, stamped at undo time; it sets completed = false and position 0;
    ///  - (b) only if the episode was part-listened: its prior position, stamped strictly AFTER (a) and sent only once (a)
    ///    has landed. An episode that was at 0 needs only (a). Position 0 on the server is what the user left it at.
    /// Sending the uncomplete for a half-listened episode alone reset it to 0:00 on every device, this one included.
    ///
    /// Plays the bulk action had queued and not yet delivered are taken back out of the queues instead; when neither the
    /// position nor the completion had left the device, the server is told nothing.
    func undoBulkAction(_ entry: BulkActionUndo) {
        // Unscoped: a bulk entry's episodes are not guaranteed to be one show's. Where two subscribed shows share a guid,
        // the entry's own show wins.
        let byGuid = subscribedEpisodesByGuid(entry.priorStates.map(\.guid), preferringFeed: entry.podcastUrl)
        bulkActions.undo(entry) { byGuid[$0] }

        // Push the restored state. Split by what each episode is being restored
        // *to* rather than by the action's kind: a mixed selection restores to a
        // mixed state, which is the whole point of capturing it per-episode.
        let restored = entry.priorStates.compactMap { prior -> (BulkActionUndo.PriorState, Episode)? in
            guard let episode = byGuid[prior.guid] else { return nil }
            return (prior, episode)
        }
        // An undo that puts an episode back to played is a mark: a playlist add still pending for it would un-complete it.
        playerManager?.noteEpisodesMarkedPlayed(Set(restored.filter { $0.0.wasPlayed }.map { $0.0.guid }))
        let undoAt = Date()
        // Strictly after (a), which is stamped `undoAt`: actions carry whole seconds.
        let restoredStamp = Int(undoAt.timeIntervalSince1970) + 1

        // The episodes this undo takes back from "played": what the bulk action completed.
        let reopened = entry.kind == .markPlayed
            ? restored.filter { !$0.0.wasPlayed && $0.1.podcastUrl != nil && $0.1.audioUrl != nil }
            : []
        var cancellation: EpisodeActionSyncService.PlayStateCancellation?
        // Positions the server never heard that the bulk finish replaced in the outbox, to be queued again if the server
        // is not told about the finish.
        var unsentToRestore: [String: EpisodeAction] = [:]
        if !reopened.isEmpty {
            // Plain values, read now: the Task below awaits, and a model read after a deletion traps.
            let serverOwnsCompletion = !episodeActionSync.infersCompletionFromActionHistory
            var owed: [String: EpisodeActionSyncService.PendingUncomplete] = [:]
            var restoredActions: [(guid: String, podcastUrl: String, audioUrl: String, position: Int, action: EpisodeAction)] = []
            for (prior, episode) in reopened {
                guard let podcastUrl = episode.podcastUrl, let audioUrl = episode.audioUrl else { continue }
                restoredActions.append((episode.guid, podcastUrl, audioUrl, prior.listenedSeconds, EpisodeAction(
                    podcast: podcastUrl, episode: audioUrl, guid: episode.guid, action: "play", timestamp: restoredStamp,
                    position: prior.listenedSeconds, started: 0, total: episode.durationSeconds,
                    device: InstallIdentity.installId)))
                if serverOwnsCompletion {
                    // (a) and (b) are owed to the server and recorded durably at the tap: one transient failure, a 429 pause
                    // or a kill must not leave the episode completed there with nothing queued to say otherwise. A pull
                    // meanwhile must not mark it played again (the relisten note covers the next few minutes, the pending
                    // entry the rest).
                    owed[episode.guid] = EpisodeActionSyncService.PendingUncomplete(
                        podcastUrl: podcastUrl, episodeUrl: audioUrl, stamp: undoAt,
                        restoredPosition: prior.listenedSeconds > 0 ? prior.listenedSeconds : nil,
                        restoredTotal: episode.durationSeconds,
                        restoredTimestamp: prior.listenedSeconds > 0 ? restoredStamp : nil)
                    episodeActionSync.noteLocalRelisten(guid: episode.guid, audioUrl: audioUrl)
                }
                if let position = prior.unsentPosition, let timestamp = prior.unsentTimestamp {
                    unsentToRestore[episode.guid] = EpisodeAction(
                        podcast: podcastUrl, episode: audioUrl, guid: episode.guid, action: "play", timestamp: timestamp,
                        position: position, started: 0, total: prior.unsentTotal, device: InstallIdentity.installId)
                }
            }
            // A delivery that has not happened yet must not happen after the undo: every queued play and completion for
            // these episodes is cancelled now (see `beginCancellingPlayState`), and the server requests below wait for
            // any request already on the wire. First, so that what the loop below queues is not cancelled with it.
            let begun = episodeActionSync.beginCancellingPlayState(forGuids: Set(restoredActions.map(\.guid)), pendingUncompletes: owed)
            cancellation = begun
            for restored in restoredActions {
                // The bulk action's `play` at the end of the episode sits in the action map. Left there it is what a Force
                // Push re-sends and what an apply reads back, so the map holds the restored position instead.
                if restored.position == 0 {
                    // gPodder: the bulk finish is still the newest play-state action, here and on the server, so the next
                    // sync replayed it. The relisten marker supersedes it (no-op off gPodder); off gPodder the map just
                    // forgets the end-of-episode position.
                    if !serverOwnsCompletion {
                        recordRelistenMarker(podcastUrl: restored.podcastUrl, guid: restored.guid, audioUrl: restored.audioUrl)
                    } else {
                        episodeActionSync.sendActionLocally(restored.action)
                    }
                } else {
                    // Part-listened: the map holds where the listener was. A gPodder server gets it through the outbox
                    // (a `play` at the true position rather than the marker's `play` at 0, which reset the episode in
                    // every other gPodder app); a YourPods server gets it as (b), after (a).
                    if !serverOwnsCompletion {
                        episodeActionSync.enqueueOutboxAction(restored.action)
                    } else {
                        episodeActionSync.sendActionLocally(restored.action)
                    }
                }
            }
            // Nothing went out for these: the server is told nothing, but a position the bulk finish replaced in the outbox
            // (and the server never heard) goes back into the queue with the stamp it was observed at.
            for guid in begun.nothingWentOutAtTheTap {
                if let unsentAction = unsentToRestore[guid] { episodeActionSync.enqueueOutboxAction(unsentAction) }
            }
        }
        // "Played again" for an undone Mark as Unplayed: durable, stamped at undo time (the uncomplete it reverses was
        // stamped at the tap, earlier).
        let replayed = entry.kind == .markUnplayed
            ? restored.filter { $0.0.wasPlayed && $0.1.podcastUrl != nil && $0.1.audioUrl != nil }
            : []
        if !replayed.isEmpty, recordsPlayStateForUpload {
            var actions: [EpisodeAction] = []
            var completions: [PendingCompletion] = []
            for (prior, episode) in replayed {
                guard let podcastUrl = episode.podcastUrl, let audioUrl = episode.audioUrl else { continue }
                let position = episode.durationSeconds ?? prior.listenedSeconds
                actions.append(EpisodeAction(
                    podcast: podcastUrl, episode: audioUrl, guid: episode.guid, action: "play",
                    timestamp: Int(undoAt.timeIntervalSince1970), position: position, started: 0,
                    total: episode.durationSeconds ?? position, device: InstallIdentity.installId))
                completions.append(PendingCompletion(
                    podcastUrl: podcastUrl, episodeUrl: audioUrl, episodeGuid: episode.guid,
                    durationSec: Double(episode.durationSeconds ?? position), eventTime: undoAt,
                    positionSec: Double(position),
                    title: episode.title, podcastTitle: episode.podcast?.title,
                    artUrl: episode.imageUrl ?? episode.podcast?.logoUrl))
            }
            episodeActionSync.enqueueOutboxActions(actions)
            // The replayed `play` goes to every profile; the completion only where something drains that outbox.
            if episodeActionSync.queuesCompletionsForUpload {
                episodeActionSync.enqueueCompletions(completions)
            } else {
                logger.debug("Skipped queueing \(completions.count) replayed completion(s): not a YourPods profile")
            }
        }

        // Only a hide or an unhide changed hidden state. Marking played or unplayed never did, so undoing one has no hide or
        // unhide to push: it un-hid, everywhere, an episode another device hid meanwhile.
        let hiddenRestores = entry.kind == .hide || entry.kind == .unhide ? restored : []
        let hides = hiddenRestores.filter { $0.0.wasHidden }
            .compactMap { pair -> (guid: String, request: ProHideEpisodeRequest)? in
                guard let audioUrl = pair.1.audioUrl, let podcastUrl = pair.1.podcastUrl else { return nil }
                return (pair.1.guid, ProHideEpisodeRequest(episodeUrl: audioUrl, podcastUrl: podcastUrl))
            }
        let unhides = hiddenRestores.filter { !$0.0.wasHidden }
            .compactMap { pair -> (guid: String, url: String)? in
                guard let audioUrl = pair.1.audioUrl else { return nil }
                return (pair.1.guid, audioUrl)
            }
        // The restores go to the server from a tracked task that backgrounding, or a second undo, cancels. Recorded pending
        // at the tap, like every other hide push, they survive that: the next sync's drain sends what the task did not.
        if recordsPlayStateForUpload, activeProfileDrainsPendingPushes {
            var pending: [(guid: String, episodeUrl: String, podcastUrl: String?, hidden: Bool)] = []
            for hide in hides { pending.append((hide.guid, hide.request.episodeUrl, hide.request.podcastUrl, true)) }
            for unhide in unhides { pending.append((unhide.guid, unhide.url, nil, false)) }
            episodeActionSync.recordPendingHiddenPushes(pending)
        }
        let replaysCompletions = !replayed.isEmpty

        let cancelling = cancellation
        let positionsToRestore = unsentToRestore
        bulkUndoPushTask?.cancel()
        bulkUndoPushTask = Task { [weak self] in
            // Tracked, so backgrounding cancels it (it can wait for requests that are on the wire).
            _ = try? await self?.withTrackedSync { [weak self] in
                await self?.pushUndo(
                    hides: hides, unhides: unhides, cancellation: cancelling, unsentToRestore: positionsToRestore,
                    replaysCompletions: replaysCompletions)
            }
        }
    }

    /// The server half of `undoBulkAction`. For each episode the bulk action completed, in this order: wait for
    /// any request in flight for it to end, cancel every play or completion for it that is not acknowledged (done at the
    /// tap), then (a) uncomplete, then (b) the prior position. The merge is GREATEST on position, so a bulk play that landed
    /// after (a) or (b) would leave the episode at its end.
    ///
    /// (a) and (b) are not sent from here: they are recorded durably at the tap (`PendingUncomplete`) and sent by
    /// `drainPendingUncompletes`, which every sync cycle also runs. A failure, a 429 pause or a kill therefore leaves them
    /// queued instead of dropped, and (b) is queued the moment its (a) lands.
    private func pushUndo(
        hides: [(guid: String, request: ProHideEpisodeRequest)],
        unhides: [(guid: String, url: String)],
        cancellation: EpisodeActionSyncService.PlayStateCancellation?,
        unsentToRestore: [String: EpisodeAction],
        replaysCompletions: Bool
    ) async {
        if let cancellation {
            let nothingWentOut = await episodeActionSync.finishCancellingPlayState(cancellation)
            // A request that was on the wire at the tap was refused and nothing else went out: the server is told nothing,
            // and a position the bulk finish replaced in the outbox goes back.
            for guid in nothingWentOut.subtracting(cancellation.nothingWentOutAtTheTap) {
                if let unsentAction = unsentToRestore[guid] { episodeActionSync.enqueueOutboxAction(unsentAction) }
            }
        }
        guard !Task.isCancelled else { return }
        guard let client = self.syncClient else { return }
        // A failure leaves the pending record (made at the tap) for the next sync's drain.
        if !hides.isEmpty {
            do {
                try await client.hideEpisodes(hides.map(\.request))
                episodeActionSync.clearPendingHiddenPushes(guids: hides.map(\.guid))
            } catch { self.syncLogger.error("Undo hide-restore push failed — will retry next sync: \(error.localizedDescription)") }
        }
        if !unhides.isEmpty {
            do {
                try await client.unhideEpisodes(unhides.map(\.url))
                episodeActionSync.clearPendingHiddenPushes(guids: unhides.map(\.guid))
            } catch { self.syncLogger.error("Undo unhide-restore push failed for \(unhides.count) episode(s) — will retry next sync: \(error.localizedDescription)") }
        }

        // (a), then (b) queued at once for each episode whose (a) landed; the first systemic failure or a running
        // Retry-After ends the pass and leaves the rest queued.
        await episodeActionSync.drainPendingUncompletes(using: client)
        await self.flushPendingEpisodeActions()
        if replaysCompletions, let current = self.syncClient {
            await self.drainCompletionOutbox(using: current, baselines: self.playerManager?.playbackBaselines)
        }
    }

    // MARK: - Hidden / Played Repair

    /// Clear played flags the pre-26.9 hide primitive forged. Runs once.
    ///
    /// See `HiddenPlayedRepair`. Called at launch rather than lazily from a
    /// view: the app icon badge and Home's counts read played state too, so a
    /// library that only repairs when the user opens a podcast keeps lying
    /// everywhere else.
    @discardableResult
    func repairForgedPlayedStateIfNeeded() -> Int {
        bulkActions.repairForgedPlayedState(in: subscriptions) { podcast in
            // Effective setting: the per-podcast override, else the global
            // default. Absent a SettingsManager we answer `true` — the
            // conservative direction, declining the repair rather than
            // clearing plays we cannot vouch for.
            guard let settingsManager else { return true }
            return podcast.effectiveSettings.archiveOnComplete ?? settingsManager.defaultArchiveOnComplete
        }
    }

    // MARK: - Duration-Based Auto-Hide Sweep

    /// The foreground's auto-hide sweep. It runs before that foreground's sync has pulled Up Next, so on a YourPods
    /// profile, whose sync pulls the queue, an episode just queued on the web would look unqueued here. That profile
    /// leaves the sweep to the end of its sync (`refreshAndSync`), after the pull; every other profile sweeps now.
    @discardableResult
    func autoHideOnForeground(settingsManager: SettingsManager, downloadManager: DownloadManager? = nil) async -> Int {
        guard !activeProfileDrainsPendingPushes else {
            logger.debug("Foreground auto-hide left to the end of sync: this profile's sync pulls Up Next first")
            return 0
        }
        return await self.autoHideUnplayedEpisodes(settingsManager: settingsManager, downloadManager: downloadManager)
    }
    
    /// Sweep all subscriptions and hide episodes that have been unplayed
    /// for longer than the configured threshold.
    ///
    /// Which shows: a show's own N > 0 applies on its own, even with the global switch off; 0 turns the show off; nil
    /// uses this device's default (the global switch and days). The same rule as the web player.
    ///
    /// Skips: played, in-progress (listenedSeconds > 0), in Up Next or playing, already-hidden, nil pubDate episodes,
    /// and everything when Up Next cannot be read.
    ///
    /// Runs at the tail of every sync, on every foreground and from Settings, so:
    /// - It reads one bounded predicate fetch instead of faulting each show's episode list on the main actor. The
    ///   fetch is over stored attributes only; the owning show is resolved afterwards, because `Episode.podcastUrl`
    ///   is computed.
    /// - It stops at a cancellation, before it writes anything. The hides, the undo log and the pending
    ///   record are written together, after the last gate.
    /// - On a YourPods profile it records the hides pending BEFORE it pushes them, and clears them once the server
    ///   confirms, so a push cut short by a lost connection or a suspension is sent by the next sync's drain
    ///   The push is awaited here, not detached.
    ///
    /// - Returns: Number of episodes newly hidden.
    @discardableResult
    func autoHideUnplayedEpisodes(
        settingsManager: SettingsManager,
        downloadManager: DownloadManager? = nil,
        now: Date = Date(),
        progressCallback: ((String, Int, Int) -> Void)? = nil,  // (podcastTitle, currentIndex, total)
        playerManager: PlayerManager? = nil
    ) async -> Int {
        let globalEnabled = settingsManager.autoHideUnplayedEnabled
        guard globalEnabled || subscriptions.contains(where: { ($0.effectiveSettings.autoHideUnplayedDays ?? 0) > 0 }) else {
            logger.debug("Auto-hide skipped: off globally and no show sets its own days")
            return 0
        }
        
        // `isDownloaded` is false for every episode until the download manager's launch repair has run, and a hide is
        // pushed to the server and the listener's other devices. Wait for it; a manager that cannot start knows
        // nothing about what is on disk, so hide nothing and let the next sweep try again.
        if let downloadManager {
            do { try await downloadManager.waitUntilReady() }
            catch {
                logger.error("Auto-hide skipped: the download manager is not ready, so downloaded episodes are unknown")
                return 0
            }
        }
        // A queued episode is never hidden, and a row adopted from the server's queue is not marked interacted. A sweep
        // that cannot read Up Next hides nothing.
        guard let player = playerManager ?? self.playerManager else {
            logger.error("Auto-hide skipped: no player, so Up Next cannot be read")
            return 0
        }
        do { try await player.audioManager.awaitQueueRestoration() }
        catch {
            logger.error("Auto-hide skipped: Up Next could not be read (restore failed or cancelled): \(error.localizedDescription)")
            return 0
        }
        guard !Task.isCancelled else { return 0 }
        
        let globalDays = settingsManager.autoHideUnplayedDays
        
        // Each subscribed show's cutoff, by feed URL. A show the user disabled the sweep for has none.
        var cutoffs: [String: Date] = [:]
        for (index, podcast) in subscriptions.enumerated() {
            progressCallback?(podcast.title, index, subscriptions.count)
            if progressCallback != nil {
                try? await Task.sleep(for: .milliseconds(40))
            }
            // Per-podcast tri-state: nil = this device's default, 0 = disabled, N = custom (applies on its own).
            // A negative N is off, as on the web.
            let effectiveDays: Int
            if let override = podcast.effectiveSettings.autoHideUnplayedDays {
                effectiveDays = override
            } else if globalEnabled {
                effectiveDays = globalDays
            } else {
                continue
            }
            guard effectiveDays > 0 else { continue }
            
            guard let cutoff = Calendar.current.date(byAdding: .day, value: -effectiveDays, to: now) else { continue }
            cutoffs[podcast.url] = cutoff
        }
        
        // Nothing past this point may start once the sync is cancelled (a BGTask expiration, or the app suspending).
        guard !Task.isCancelled, !cutoffs.isEmpty else { return 0 }
        
        // One fetch over stored attributes: `Episode.podcastUrl` is computed, so the show is matched below.
        let candidates: [Episode]
        do {
            candidates = try modelContext.fetch(FetchDescriptor<Episode>(predicate: #Predicate<Episode> {
                !$0.isPlayed && !$0.isInteracted && !$0.isStale && $0.listenedSeconds == 0
            }))
        } catch {
            logger.error("Duration auto-hide skipped: the candidate fetch failed: \(error.localizedDescription)")
            return 0
        }
        
        // Read after the last suspension, so it is the queue as it stands now. Ids, addresses and a clip row's episode:
        // a row adopted from the server can be keyed by address.
        let upNextRows = player.audioManager.queue + [player.audioManager.currentItem].compactMap { $0 }
        let upNext = Set(upNextRows.flatMap { [$0.id, $0.audioUrl, $0.queueClip?.episodeGuid].compactMap { $0 } })
        var skippedInUpNext = 0
        var toHide: [Episode] = []
        for episode in candidates {
            guard let pubDate = episode.pubDate,
                  let podcastUrl = episode.podcastUrl,
                  let cutoff = cutoffs[podcastUrl],
                  pubDate < cutoff,
                  !episodeActionSync.isHidden(guid: episode.guid)
            else { continue }
            
            // Skip downloaded episodes
            if let dm = downloadManager, dm.isDownloaded(episode.guid) { continue }
            
            if upNext.contains(episode.guid) || episode.audioUrl.map(upNext.contains) == true {
                skippedInUpNext += 1
                continue
            }
            
            toHide.append(episode)
        }
        if skippedInUpNext > 0 {
            logger.debug("Auto-hide kept \(skippedInUpNext) episode(s) in Up Next")
        }
        
        guard !toHide.isEmpty else { return 0 }
        
        // The server push. The server drops an empty address from a batch and answers 400 "no valid episodes" when
        // none is left, so a pending record of a lone blank would be resent forever. A blank address is neither recorded nor sent; the episode is still hidden here.
        var requests: [ProHideEpisodeRequest] = []
        var guids: [String] = []
        var pending: [(guid: String, episodeUrl: String, podcastUrl: String?, hidden: Bool)] = []
        for episode in toHide {
            if let podcastUrl = episode.podcastUrl, let audioUrl = episode.audioUrl,
               !audioUrl.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                requests.append(ProHideEpisodeRequest(episodeUrl: audioUrl, podcastUrl: podcastUrl))
                guids.append(episode.guid)
                pending.append((guid: episode.guid, episodeUrl: audioUrl, podcastUrl: podcastUrl, hidden: true))
            }
        }
        if requests.count < toHide.count {
            syncLogger.debug("Auto-hide push: \(toHide.count - requests.count) of \(toHide.count) episode(s) have no podcast or audio URL — hidden state stays local for them")
        }
        
        // The last gate: from here the hide, its undo log and its pending record all land, with no await between them.
        guard !Task.isCancelled else { return 0 }
        
        let changes = toHide.map { HiddenStateChange(guid: $0.guid, hidden: true) }
        episodeActionSync.applyHiddenChanges(changes, origin: .localUserAction)
        // Recorded before the request goes out, so a push that never starts is as durable as one that fails.
        if activeProfileDrainsPendingPushes {
            episodeActionSync.recordPendingHiddenPushes(pending)
        }
        
        logger.info("Duration auto-hide: hid \(toHide.count) episodes older than threshold")
        
        // Record to auto-hide log for undo
        recordAutoHideLog(episodes: toHide)
        
        guard let client = syncClient, !requests.isEmpty, !Task.isCancelled else { return toHide.count }
        do {
            try await client.hideEpisodes(requests)
            episodeActionSync.clearPendingHiddenPushes(guids: guids)
        } catch {
            // The local hide stands; on a YourPods profile the pending record is what the next sync's drain sends.
            syncLogger.error("Auto-hide push failed for \(requests.count) episode(s) — will retry next sync: \(error.localizedDescription)")
        }
        
        return toHide.count
    }
    
    // MARK: - Auto-Hide Log
    
    struct AutoHideLogEntry: Codable {
        var count: Int
        var guids: [String]
        var lastUpdated: Date
    }
    
    private static let autoHideLogKey = "autoHideLog"
    
    /// Record auto-hidden episodes in the log, keyed by podcast URL.
    private func recordAutoHideLog(episodes: [Episode]) {
        guard !episodes.isEmpty else { return }
        var log = loadAutoHideLog()
        
        // Group by podcast URL
        for ep in episodes {
            let key = ep.podcastUrl ?? "unknown"
            var entry = log[key] ?? AutoHideLogEntry(count: 0, guids: [], lastUpdated: Date())
            entry.count += 1
            entry.guids.append(ep.guid)
            entry.lastUpdated = Date()
            log[key] = entry
        }
        
        saveAutoHideLog(log)
    }
    
    /// Load the auto-hide log, pruning entries older than 30 days.
    func loadAutoHideLog() -> [String: AutoHideLogEntry] {
        guard let data = UserDefaults.standard.data(forKey: Self.autoHideLogKey),
              var log = try? JSONDecoder().decode([String: AutoHideLogEntry].self, from: data)
        else { return [:] }
        
        let cutoff = Calendar.current.date(byAdding: .day, value: -30, to: Date()) ?? Date()
        log = log.filter { $0.value.lastUpdated > cutoff }
        return log
    }
    
    private func saveAutoHideLog(_ log: [String: AutoHideLogEntry]) {
        if let data = try? JSONEncoder().encode(log) {
            UserDefaults.standard.set(data, forKey: Self.autoHideLogKey)
        }
    }
    
    /// Undo all auto-hidden episodes for a specific podcast URL.
    func undoAutoHide(forPodcastUrl podcastUrl: String) {
        var log = loadAutoHideLog()
        guard let entry = log[podcastUrl] else { return }
        
        // Unhide all guids
        let changes = entry.guids.map { HiddenStateChange(guid: $0, hidden: false) }
        episodeActionSync.applyHiddenChanges(changes, origin: .localUserAction)
        
        // One bounded fetch of the entry's guids in this show (the log is keyed by the show), read before the Task: a
        // model read after a deletion traps.
        let byGuid = subscribedEpisodesByGuid(entry.guids, inFeed: podcastUrl)
        var urls: [String] = []
        var guids: [String] = []
        var pending: [(guid: String, episodeUrl: String, podcastUrl: String?, hidden: Bool)] = []
        for guid in entry.guids {
            guard let audioUrl = byGuid[guid]?.audioUrl else { continue }
            urls.append(audioUrl)
            guids.append(guid)
            pending.append((guid: guid, episodeUrl: audioUrl, podcastUrl: podcastUrl, hidden: false))
        }
        // Recorded pending before the network attempt, like every other unhide. The map is keyed by guid, so this
        // also replaces a hide the sweep left pending: the next drain re-sent that one and hid the episodes again on
        // the server.
        if activeProfileDrainsPendingPushes {
            episodeActionSync.recordPendingHiddenPushes(pending)
        }
        if urls.count < entry.guids.count {
            syncLogger.debug("Undo auto-hide push: \(entry.guids.count - urls.count) of \(entry.guids.count) episode(s) not found locally or without an audio URL — those unhides stay local")
        }

        // Server sync
        Task {
            guard let client = syncClient else { return }
            guard !urls.isEmpty else { return }
            do {
                try await client.unhideEpisodes(urls)
                episodeActionSync.clearPendingHiddenPushes(guids: guids)
            } catch {
                syncLogger.error("Undo auto-hide push failed for \(urls.count) episode(s) — will retry next sync: \(error.localizedDescription)")
            }
        }

        // Remove from log
        log.removeValue(forKey: podcastUrl)
        saveAutoHideLog(log)
    }
    
    private func withUnsubscribeSuppression(feedURL: String, lease: EpisodeDiscoveryLease,
                                            apply: @escaping @MainActor () -> Bool) async -> Bool {
        guard !Task.isCancelled, discoveryCoordinator.isCurrent(lease), discoveryOwnerKey == lease.ownerKey else { return false }
        let store = syncStore
        do {
            let resource = EpisodeDiscoveryTarget(episodeID: nil, feedURL: feedURL, episodeGUID: "", audioURL: nil)
            return try await discoveryCoordinator.withSuppression(lease, resources: [resource]) {
                guard let receipt = await store.suppressPendingEpisodeWork(feedURL: feedURL, ownerKey: lease.ownerKey),
                      !Task.isCancelled, self.discoveryCoordinator.isCurrent(lease), self.discoveryOwnerKey == lease.ownerKey,
                      receipt.rows.allSatisfy({ $0.feedURL == feedURL && $0.ownerKey == lease.ownerKey }) else { return false }
                return apply()
            }
        } catch {
            syncLogger.info("Unsubscribe discovery suppression deferred: \(error.localizedDescription)")
            return false
        }
    }

    @discardableResult
    func removeSubscription(_ podcast: Podcast, downloads: UnsubscribeDownloads = .keep) async -> Bool {
        let url = podcast.url
        guard let lease = captureDiscoveryLease(), lease.ownerKey == discoveryOwnerKey else { return false }
        let removalClient = syncClient
        let removalDevice = deviceId
        let removed = await withUnsubscribeSuppression(feedURL: url, lease: lease) {
            guard podcast.modelContext === self.modelContext, podcast.url == url else { return false }
            // The last chance to preserve Favorites and retained-download snapshots.
            self.backfillFavoriteSnapshots()
            self.settleDownloads(of: podcast, disposition: downloads)
            self.disassociateFromCurrentProfile(url: url)
            self.forgetPodcastSettingsRecord(forUrl: url)
            self.clearPendingSubscriptionAdd(url)
            self.modelContext.delete(podcast)
            guard self.modelContext.safeSave() else { return false }
            self.loadSubscriptions()
            // Normal subscription sync confirms and retires this removal.
            self.addPendingSubscriptionRemoval(url)
            return true
        }
        guard removed else { return false }
        // An explicit unsubscribe is a removal event. Observation only.
        onSubscriptionsLeftLibrary?([url], .userUnsubscribed)
        // This validator described rows we just deleted; do not permit a
        // future re-subscribe to get a 304 for content no longer in the store.
        await rssService.invalidateValidators(for: [url])
        guard !Task.isCancelled, discoveryCoordinator.isCurrent(lease),
              discoveryOwnerKey == lease.ownerKey else { return true }
        if let client = removalClient {
            do {
                _ = try await client.pushSubscriptions(add: [], remove: [url], deviceId: removalDevice)
                logger.info("Pushed subscription removal to server: \(url)")
            } catch {
                logger.error("Failed to push subscription removal (will retry on next sync): \(error.localizedDescription)")
            }
        }
        return true
    }

    
    // MARK: - Sync-Optimized Subscription Methods
    
    /// Filter a list of feed URLs to only those not already subscribed.
    /// Used by syncSubscriptions to skip already-known feeds.
    func filterNewSubscriptionUrls(_ urls: [String]) -> [String] {
        let subscribedUrls = Set(subscriptions.map(\.url))
        return urls.filter { !subscribedUrls.contains($0) }
    }
    
    /// Determines which subscriptions need to be pushed to the server as adds.
    /// Only URLs the user explicitly added on this device (pendingSubscriptionAdds)
    /// that the server doesn't have yet are eligible.
    ///
    /// ⚠️ Do NOT fall back to "any local URL not on server" — that pattern re-adds
    /// podcasts that were deleted from another device (the web / gPodder client).
    /// The server is authoritative for cross-device state.
    ///
    /// Exception: `forcePushToServer` intentionally bypasses this and pushes all
    /// local URLs — it is a recovery tool, not a sync tool.
    func localSubscriptionsToUpload(serverUrls: Set<String>) -> [String] {
        let pendingAdds = pendingSubscriptionAdds()
        return Array(pendingAdds.subtracting(serverUrls))
    }

    // MARK: - Pending Subscription Adds
    // Tracks URLs the user explicitly subscribed to on this device since the last sync.
    // Only these are pushed to the server as adds during syncSubscriptions.
    // This prevents re-adding podcasts that were deleted from the server by another device.

    private func pendingAddsKey(forProfileId profileId: String? = nil) -> String {
        "pendingSubscriptionAdds_\(profileId ?? activeProfileId ?? "global")"
    }

    /// Returns the set of URLs the user added locally that haven't been confirmed by the server.
    func pendingSubscriptionAdds() -> Set<String> {
        Set(UserDefaults.standard.stringArray(forKey: pendingAddsKey()) ?? [])
    }

    /// Records a URL as a locally-initiated add (called in subscribeToFeed before the network push).
    func addPendingSubscriptionAdd(_ url: String) {
        var set = pendingSubscriptionAdds()
        set.insert(url)
        UserDefaults.standard.set(Array(set), forKey: pendingAddsKey())
    }

    /// Clears a URL from the pending-add set once the server confirms it: a successful push, or the server already listing it.
    /// `profileId` names another profile's set, such as the one an import started on before a switch.
    func clearPendingSubscriptionAdd(_ url: String, forProfileId profileId: String? = nil) {
        let key = pendingAddsKey(forProfileId: profileId)
        var set = Set(UserDefaults.standard.stringArray(forKey: key) ?? [])
        set.remove(url)
        UserDefaults.standard.set(Array(set), forKey: key)
    }

    // MARK: - Pending Subscription Fetches
    // Tracks shows the server's delta added that this device has not stored: the feed was down, or the store declined
    // the write. A delta client (gPodder) never lists a show twice and the cursor moves on regardless, so without this
    // record such a show is lost until the user runs Force Pull. `syncSubscriptionsBody` retries these.

    private func pendingFetchesKey(forProfileId profileId: String) -> String {
        "pendingSubscriptionFetches_\(profileId)"
    }

    private func storedPendingFetches(forProfileId profileId: String) -> Set<String> {
        Set(UserDefaults.standard.stringArray(forKey: pendingFetchesKey(forProfileId: profileId)) ?? [])
    }

    /// Replaces a profile's pending set. An empty set removes the key, and an unchanged set writes nothing.
    private func setPendingSubscriptionFetches(_ urls: Set<String>, forProfileId profileId: String) {
        guard urls != storedPendingFetches(forProfileId: profileId) else { return }
        let key = pendingFetchesKey(forProfileId: profileId)
        if urls.isEmpty {
            UserDefaults.standard.removeObject(forKey: key)
        } else {
            UserDefaults.standard.set(urls.sorted(), forKey: key)
        }
    }

    /// Returns the URLs the server added that this device failed to fetch or store, for the active profile.
    func pendingSubscriptionFetches() -> Set<String> {
        storedPendingFetches(forProfileId: activeProfileId ?? "global")
    }

    // MARK: - Pending Subscription Removals
    // Tracks URLs that the user has deleted locally, so syncSubscriptions can
    // push the removal before pulling and filter bounce-backs from the server.

    private func pendingRemovalsKey() -> String {
        let profileId = activeProfileId ?? "global"
        return "pendingSubscriptionRemovals_\(profileId)"
    }

    /// Returns the set of URLs pending removal on the server.
    func pendingSubscriptionRemovals() -> Set<String> {
        let arr = UserDefaults.standard.stringArray(forKey: pendingRemovalsKey()) ?? []
        return Set(arr)
    }

    /// Records a URL to be removed from the server on the next sync.
    func addPendingSubscriptionRemoval(_ url: String) {
        var pending = pendingSubscriptionRemovals()
        pending.insert(url)
        UserDefaults.standard.set(Array(pending), forKey: pendingRemovalsKey())
    }

    /// Removes a URL from the active profile's pending-removal set: after a sync confirmed the push, or when the user
    /// subscribes to the show again.
    func clearPendingSubscriptionRemoval(_ url: String) {
        var pending = pendingSubscriptionRemovals()
        pending.remove(url)
        UserDefaults.standard.set(Array(pending), forKey: pendingRemovalsKey())
    }

    
    /// Force push all local data to the server: subscriptions first, then the local action map (every position and played
    /// flag the server does not already have, with the stamp it was observed at), then a regular episode-action sync.
    /// Called by the "Force Push to Server" button in Settings.
    /// Unlike the regular sync, this always pushes local subscriptions regardless of sync state.
    func forcePushToServer() async -> [SyncConflict] {
        guard let client = syncClient else {
            logger.info("No sync client — skipping force push")
            return []
        }
        
        // 1. Push subscriptions
        let localUrls = subscriptions.map(\.url)
        if !localUrls.isEmpty {
            do {
                _ = try await client.pushSubscriptions(add: localUrls, remove: [], deviceId: deviceId)
                logger.info("Force pushed \(localUrls.count) subscriptions to server")
            } catch {
                logger.error("Force push subscriptions failed: \(error.localizedDescription)")
            }
        }
        
        // 2. Upload the whole local action map, every action with the stamp it was observed at (gap5-8). The regular sync
        // below only flushes the outbox, which is usually empty and never held what was recorded while paused or before a
        // profile existed.
        // Tracked, so backgrounding cancels it (it can sit through several Retry-After waits).
        let tracked = try? await withTrackedSync { [weak self] in
            guard let self else { return EpisodeActionSyncService.ActionMapUpload() }
            return await self.episodeActionSync.uploadActionMap(using: client)
        }
        let upload = tracked ?? EpisodeActionSyncService.ActionMapUpload(stoppedBy: "cancelled")
        logger.info("Force push: \(upload.sent) episode action(s) uploaded, \(upload.skippedAlreadyOnServer) already on the server\(upload.stoppedBy.map { ", stopped: \($0)" } ?? "")")
        if let reason = upload.stoppedBy, reason != "cancelled" { lastSyncError = reason }
        
        // 3. Sync episode actions with deviceWins to preserve local positions. Force Push is the user's explicit "this
        // device is right", so this one path pulls with the device's side winning whatever `syncConflictStrategy` says.
        let conflicts = (try? await syncEpisodeActions(strategy: .deviceWins)) ?? []
        return conflicts
    }
    
    /// Force pull all data from the server: resets sync timestamps, pulls subscriptions
    /// and episode actions. Called by the "Force Pull from Server" button in Settings.
    /// This is a recovery tool for account switches and sync issues.
    func forcePullFromServer(strategy: SyncStrategy = .serverWins) async throws -> [SyncConflict] {
        guard syncClient != nil else {
            logger.info("No sync client — skipping force pull")
            return []
        }

        let profileId = activeProfileId ?? "global"

        // 1. Reset subscription sync timestamp so the server returns its complete list
        UserDefaults.standard.set(0, forKey: "lastSubscriptionSync_\(profileId)")
        logger.info("Force pull: reset lastSubscriptionSync for profile \(profileId) to 0")
        // The recovery tool starts the per-podcast settings pull over too: the next one is full, not a delta from a cursor
        // that may be what drifted.
        removePodcastSettingsCursors(profileId: profileId)

        // 3. Pull subscriptions (full sync since timestamp = 0). Tracked like `syncSubscriptions()`, whose body this
        // runs, with one difference: the body's cancellation gates return `[]` rather than throw, so a step that
        // backgrounding cancelled looked like a finished pull. The check runs inside the tracked task, which is the one
        // `cancelActiveSync()` cancels.
        _ = try await withTrackedSync { [weak self] () async throws -> [URLRewriteConflict] in
            guard let self else { throw CancellationError() }
            let rewrites = try await self.syncSubscriptionsBody()
            try Task.checkCancellation()
            return rewrites
        }

        // The map is cleared only now that the pull has returned. `clearActionMapAndConflicts()` persists at once,
        // so clearing it first made an offline Force Pull erase this device's listening positions durably, with
        // nothing from the server to replace them. A throw above, a cancellation included, leaves it
        // untouched. It is still cleared before the episode-action pull below, so a stale local position cannot
        // conflict with the server's.
        let clearedCount = actionMap.count
        episodeActionSync.clearActionMapAndConflicts()
        logger.info("Force pull: cleared actionMap (\(clearedCount)) and conflict counts")

        // 4. Pull episode actions using the user's configured conflict strategy
        let conflicts = (try? await syncEpisodeActions(strategy: strategy)) ?? []

        logger.info("Force pull complete: subscriptions and episode actions synced")
        return conflicts
    }
    
    /// Persist a podcast and its episodes from pre-parsed RSS data.
    /// Optimized for batch sync: does NOT call loadSubscriptions() or push to server.
    /// Caller is responsible for calling loadSubscriptions() and modelContext.save()
    /// after the batch is complete.
    func persistPodcastFromSync(url: String, parsed: ParsedPodcast, episodes: [ParsedEpisode]) {
        // Guard: skip if already in SwiftData (dedup safety net)
        let descriptor = FetchDescriptor<Podcast>(predicate: #Predicate { $0.url == url })
        if let existing = try? modelContext.fetch(descriptor), !existing.isEmpty {
            logger.debug("persistPodcastFromSync: skipping duplicate URL: \(url)")
            associateWithCurrentProfile(url: url)
            return
        }
        
        let podcast = Podcast(
            url: url,
            title: parsed.title,
            podcastDescription: parsed.description,
            logoUrl: parsed.logoUrl,
            website: parsed.website,
            author: parsed.author
        )
        podcast.sortOrder = subscriptions.count
        
        // Map new spec fields
        FeedMetadataMapper.apply(parsed, to: podcast)

        // Set markedPlayedBefore to now so we don't flood the queue with back catalog
        podcast.effectiveSettings.markedPlayedBefore = Date()

        modelContext.insert(podcast)

        // Insert episodes
        for ep in episodes {
            let episode = Episode(
                guid: ep.guid,
                title: ep.title,
                episodeDescription: ep.description,
                audioUrl: ep.audioUrl,
                pubDate: ep.pubDate,
                imageUrl: ep.imageUrl,
                durationSeconds: ep.durationSeconds,
                link: ep.link,
                chaptersUrl: ep.chaptersUrl,
                transcriptUrl: ep.transcriptUrl,
                podcast: podcast
            )
            FeedMetadataMapper.apply(ep, to: episode)
            modelContext.insert(episode)
        }

        // Associate with current profile (does NOT reload subscriptions)
        associateWithCurrentProfile(url: url)
        
        logger.info("Persisted from sync: \(parsed.title) with \(episodes.count) episodes")
    }
    
    // MARK: - Local Folder Filing

    private enum FolderFilingReason {
        case automaticGenre
        case requestedGenre
        case importFolder
    }

    func groupLibraryDidChange() {
        groupLibraryRevision &+= 1
    }

    /// Saves a newly inserted show that was just associated with the active profile.
    @discardableResult
    func fileNewPodcast(_ podcast: Podcast, inFolder folderName: String? = nil) -> Bool {
        guard let profileId = activeProfileId,
              let name = folderName ?? PodcastGroup.genre(in: podcast.categories) else {
            return false
        }
        let known = Set(PodcastGroup.loadGroups(forProfileId: profileId).map(\.id))
        guard isUngroupedForFiling(podcast, knownGroupIds: known, heldByAnyProfile: PodcastGroup.idsHeldByAnyProfile) else {
            return false
        }
        let reason: FolderFilingReason = folderName == nil ? .automaticGenre : .importFolder
        return fileShows([(podcast, name)], reason: reason, profileId: profileId) == 1
    }

    /// The number of eligible shows, or nil if the profile's folder storage cannot be read.
    func genreOrganizationPreview() -> Int? {
        guard let profileId = activeProfileId else { return 0 }
        guard PodcastGroup.loadGroupsChecked(forProfileId: profileId) != .corrupt else { return nil }
        return genreCandidates(forProfileId: profileId).count
    }

    /// Rechecks the preview's profile and candidates, returning the count successfully saved.
    /// Nil means the profile changed or its folders could not be saved.
    func organizeUngroupedShowsByGenre(forProfile profileId: String?) -> Int? {
        guard profileId == activeProfileId else { return nil }
        guard let profileId else { return 0 }
        return fileShows(genreCandidates(forProfileId: profileId), reason: .requestedGenre, profileId: profileId)
    }

    private func genreCandidates(forProfileId profileId: String) -> [(Podcast, String)] {
        let urls = subscriptionUrls(for: profileId)
        let known = Set(PodcastGroup.loadGroups(forProfileId: profileId).map(\.id))
        // Every profile's folders are read once, and only when a show holds an id this profile does not.
        var heldAnywhere: Set<String>?
        func held() -> Set<String> {
            if let heldAnywhere { return heldAnywhere }
            let ids = PodcastGroup.idsHeldByAnyProfile()
            heldAnywhere = ids
            return ids
        }
        return subscriptions.compactMap { podcast in
            guard podcast.modelContext != nil, !podcast.isDeleted, urls.contains(podcast.url),
                  isUngroupedForFiling(podcast, knownGroupIds: known, heldByAnyProfile: held),
                  let genre = PodcastGroup.genre(in: podcast.categories) else { return nil }
            return (podcast, genre)
        }
    }

    /// Whether filing may put `podcast` in a folder of the profile whose folder ids are `knownGroupIds`: it has no folder, or
    /// one no local profile holds, which was removed elsewhere and is listed as ungrouped. A show under
    /// another profile's folder keeps it: `Podcast.groupId` is shared, and filing it here would take it out of that folder.
    private func isUngroupedForFiling(_ podcast: Podcast, knownGroupIds: Set<String>,
                                      heldByAnyProfile: () -> Set<String>) -> Bool {
        guard let groupId = podcast.groupId else { return true }
        guard !knownGroupIds.contains(groupId) else { return false }
        return !heldByAnyProfile().contains(groupId)
    }

    /// One synchronous read-modify-save on the main actor, shared by subscription, import and bulk organization.
    private func fileShows(_ shows: [(Podcast, String)], reason: FolderFilingReason, profileId: String) -> Int? {
        let stored = PodcastGroup.loadGroupsChecked(forProfileId: profileId)
        let original: [PodcastGroup]
        switch stored {
        case .notFound: original = []
        case .loaded(let groups): original = groups
        case .corrupt:
            logger.error("Groups: the saved folders could not be read; genre or import filing skipped")
            return nil
        }
        guard !shows.isEmpty else { return 0 }

        let isGenre = reason != .importFolder
        var groups = original
        let assignments = shows.map { podcast, name in
            (podcast, PodcastGroup.filingGroupID(named: name, isGenre: isGenre, in: &groups))
        }
        let addedGroups = groups.count != original.count
        // Save folder definitions first so a process interruption cannot strand an assignment under an unknown ID.
        if addedGroups, !PodcastGroup.saveGroups(groups, forProfileId: profileId) { return nil }

        // A folder automatic filing creates may adopt the server's folder of the same name before it is ever pushed
        // (`foldGenreFolders`); a folder a person made, or a bulk organization or an import created, never does.
        let priorAutomaticFolders: [String: String]?
        if reason == .automaticGenre && addedGroups {
            let previous = automaticGroupFolders(forProfileId: profileId)
            priorAutomaticFolders = previous
            let originalIds = Set(original.map(\.id))
            var next = previous
            for group in groups where !originalIds.contains(group.id) { next[group.id] = group.name }
            saveAutomaticGroupFolders(next, forProfileId: profileId)
        } else {
            priorAutomaticFolders = nil
        }

        let priorAutomatic: [String: AutomaticGroupAssignment]?
        if reason == .automaticGenre {
            let previous = automaticGroupAssignments(forProfileId: profileId)
            priorAutomatic = previous
            var next = previous
            for (podcast, groupId) in assignments {
                next[podcast.url] = AutomaticGroupAssignment(groupId: groupId, id: UUID())
            }
            // Record before the SwiftData write. The merge considers a marker only when the stored folder matches.
            saveAutomaticGroupAssignments(next, forProfileId: profileId)
        } else {
            priorAutomatic = nil
        }

        // A show may hold an id no folder here has: a failed save puts that id back, not nil.
        let priorGroupIds = assignments.map { $0.0.groupId }
        for (podcast, groupId) in assignments { podcast.groupId = groupId }
        do {
            try saveContext()
        } catch {
            for ((podcast, _), prior) in zip(assignments, priorGroupIds) { podcast.groupId = prior }
            if let priorAutomatic { saveAutomaticGroupAssignments(priorAutomatic, forProfileId: profileId) }
            if let priorAutomaticFolders { saveAutomaticGroupFolders(priorAutomaticFolders, forProfileId: profileId) }
            if addedGroups {
                if stored == .notFound {
                    PodcastGroup.removeGroups(forProfileId: profileId)
                } else {
                    PodcastGroup.saveGroups(original, forProfileId: profileId)
                }
            }
            logger.error("Groups: filing could not be saved: \(error.localizedDescription)")
            return nil
        }

        if reason != .automaticGenre {
            let urls = Set(shows.map { $0.0.url })
            clearAutomaticGroupAssignments(forProfileId: profileId) { url, _ in urls.contains(url) }
        }
        groupLibraryDidChange()
        logger.info("⟦groups⟧ Filed \(shows.count) show(s) by \(isGenre ? "genre" : "import folder")")
        return shows.count
    }

    // MARK: - Groups Sync (YourPods Pro)

    /// Merge server groups into local **by id**, field-by-field.
    ///
    /// Previously this returned early whenever ANY local group existed
    /// (`guard local.isEmpty else { return }`), which made the pull structurally
    /// incapable of ever repairing anything: once a device had created even one
    /// group of its own, it could never again adopt a group created elsewhere.
    /// Merge semantics:
    ///   - A server group whose id this device has never seen is **adopted**
    ///     (cross-device create).
    ///   - A server group whose id this device already has is **overwritten
    ///     field-by-field with the server's copy** — name, sortOrder, iconName,
    ///     colorHex. This fixes half of the icon-clobber bug: iOS create always wrote
    ///     `"folder.fill"` and a full-replace push clobbered a web-chosen icon on
    ///     the very next sync; adopting the server's fields on pull is the other
    ///     half of that fix. (Under the normal push-then-pull flow this is a
    ///     no-op refresh — the server already reflects what was just pushed. It
    ///     matters on the 409 version-conflict path, where the caller passes the
    ///     conflict body's `serverGroups` here to re-merge from confirmed state.)
    ///   - A local group whose id is absent from `serverGroups` is kept, unless it is in `seenBefore`: a group this device
    ///     saw in an earlier complete read of the server's list, which `serverGroups` (also a complete read) now omits, was
    ///     deleted elsewhere and is **removed** here (the rule agreed with the server).
    ///     A group no read has shown is new, and is kept. The caller passes a non-empty `seenBefore` only for
    ///     a complete read (`syncGroupsPushThenPull`), so a failed or unreadable read never removes anything. The shows in
    ///     a removed group are listed as ungrouped, and the assignments step settles where each one goes.
    func applyServerGroups(_ serverGroups: [ProGroup], profileId: String, seenBefore: Set<String> = []) {
        let local = PodcastGroup.loadGroups(forProfileId: profileId)
        guard !serverGroups.isEmpty || !local.isEmpty else { return }

        var byId = Dictionary(uniqueKeysWithValues: local.map { ($0.id, $0) })
        let serverIds = Set(serverGroups.map(\.id))
        let removed = Set(local.map(\.id)).intersection(seenBefore).subtracting(serverIds)
        for id in removed { byId[id] = nil }
        var adopted = 0
        var updated = 0
        for serverGroup in serverGroups {
            if var existing = byId[serverGroup.id] {
                if existing.name != serverGroup.name
                    || existing.sortOrder != serverGroup.sortOrder
                    || existing.iconName != serverGroup.iconName
                    || existing.colorHex != serverGroup.colorHex {
                    existing.name = serverGroup.name
                    existing.sortOrder = serverGroup.sortOrder
                    existing.iconName = serverGroup.iconName
                    existing.colorHex = serverGroup.colorHex
                    byId[serverGroup.id] = existing
                    updated += 1
                }
            } else {
                byId[serverGroup.id] = PodcastGroup(
                    id: serverGroup.id,
                    name: serverGroup.name,
                    sortOrder: serverGroup.sortOrder,
                    iconName: serverGroup.iconName,
                    colorHex: serverGroup.colorHex
                )
                adopted += 1
            }
        }

        guard adopted > 0 || updated > 0 || !removed.isEmpty else { return }

        let merged = byId.values.sorted { $0.sortOrder < $1.sortOrder }
        PodcastGroup.saveGroups(merged, forProfileId: profileId)
        if !removed.isEmpty { forgetStarterMarkers(inRemovedGroups: removed, profileId: profileId) }
        groupLibraryDidChange()
        logger.info("Groups: merged server state — \(adopted) adopted, \(updated) updated, \(removed.count) removed (deleted elsewhere), \(merged.count) total")
    }

    /// Forgets the starter markers that name `groupIds`, which another device deleted. The shows keep the id: no folder holds it
    /// any more, so they are listed as ungrouped (`PodcastGroup.effectiveGroupId`), and the assignments step that follows reads
    /// a folder the base named and this profile no longer holds as "not edited here", so each show takes the server's row (or
    /// is cleared when the server has none, `GroupAssignmentMerge`). Clearing the id here would read as the listener's own
    /// ungroup and override the server's row.
    private func forgetStarterMarkers(inRemovedGroups groupIds: Set<String>, profileId: String) {
        clearAutomaticGroupAssignments(forProfileId: profileId) { _, placement in groupIds.contains(placement.groupId) }
    }

    /// Puts `podcasts` in `groupId` (nil ungroups them) because a person asked, and saves.
    ///
    /// This is the only writer of the "a person ungrouped the last grouped show" intent that lets the next assignments push be an
    /// empty replace (`allowEmpty`, the sync contract client rule 2): the flag is recorded when the grouped shows among the
    /// subscriptions go from some to none. Every view that moves a show between folders routes here. The importer's
    /// `addImportedPodcast` sets a group on a show it has just inserted and is never an ungroup.
    func setGroupFromUser(_ groupId: String?, for podcasts: [Podcast]) {
        // Only a show under a folder this profile holds counts as grouped: `Podcast.groupId` is shared by every profile, and
        // a show under another profile's folder is ungrouped here (and listed that way, `PodcastGroup.grouping`).
        let profileId = settingsManager?.activeProfileId ?? activeProfileId ?? "global"
        let knownGroupIds = Set(PodcastGroup.loadGroups(forProfileId: profileId).map(\.id))
        func hasGroupedShows() -> Bool {
            subscriptions.contains { PodcastGroup.effectiveGroupId($0.groupId, knownGroupIds: knownGroupIds) != nil }
        }
        let hadGroupedShows = hasGroupedShows()
        for podcast in podcasts { podcast.groupId = groupId }
        do {
            try saveContext()
            if !podcasts.isEmpty {
                // Even choosing the current starter folder turns it into a deliberate assignment.
                let urls = Set(podcasts.map(\.url))
                clearAutomaticGroupAssignments(forProfileId: profileId) { url, _ in urls.contains(url) }
                groupLibraryDidChange()
            }
        } catch {
            logger.error("Groups: could not save a group change: \(error.localizedDescription)")
        }
        if hadGroupedShows && !hasGroupedShows() {
            UserDefaults.standard.set(UUID().uuidString, forKey: Self.groupAssignmentsDeliberatelyEmptiedKey(profileId: profileId))
            logger.info("Groups: a person ungrouped the last grouped show — the next assignments push may be an empty replace")
        }
    }

    /// Records that a person deleted these folders, so the next assignments sync takes the server's rows for them away.
    ///
    /// Deleting a folder ungroups its shows here (`setGroupFromUser`), and the groups sync then sends the list without it, but
    /// the server's assignment rows that name it stay: the merge reads only rows on folders this device holds,
    /// so it sees no difference and pushes nothing. Without a person's say-so the orphans are the server's
    /// to keep, so the deletion is recorded as an act, spent by the push that follows (`syncGroupAssignmentsPullMergePush`).
    /// YourPods Pro only: nothing else pushes assignments, so nothing else keeps a record nothing would spend.
    func recordGroupsDeletedByUser(_ groupIds: Set<String>, profileId: String) {
        guard !groupIds.isEmpty, settingsManager?.activeProfile?.profileType == .yourpodsPro else { return }
        let merged = groupAssignmentsDeletedGroups(profileId: profileId).union(groupIds)
        guard let data = try? JSONEncoder().encode(merged.sorted()) else { return }
        UserDefaults.standard.set(data, forKey: Self.groupAssignmentsDeletedGroupsKey(profileId: profileId))
    }

    /// Builds the `[ProGroup]` array for `POST /groups/sync` from local UserDefaults storage.
    func buildGroupsForSync(profileId: String) -> [ProGroup] {
        PodcastGroup.loadGroups(forProfileId: profileId).map { group in
            ProGroup(
                id: group.id,
                name: group.name,
                sortOrder: group.sortOrder,
                iconName: group.iconName,
                colorHex: group.colorHex
            )
        }
    }

    /// Push-then-pull groups sync — the correct order to prevent deletion bounce-back,
    /// hardened against the empty-push wipe.
    ///
    /// **Why push first?**
    /// If the app pulls before pushing, a user's local deletion gets overwritten by the
    /// stale server state, then the stale state is pushed back — the deletion is lost.
    ///
    /// **Pull first, once.** A device that has never completed a full read of this account's list reads it before its first
    /// push, and that push carries the read's `baseVersion`. Push-then-pull applies
    /// from then on.
    ///
    /// **Safety gates, in order, before a push is ever sent:**
    ///   1. A decode failure reading local storage (`PodcastGroup.loadGroupsChecked`)
    ///      withholds the push — a corrupt blob must never be read as "no groups" and
    ///      pushed as a deletion. The pull below still runs, so a valid server copy can
    ///      overwrite the corrupt blob (self-healing).
    ///   2. An empty local list is refused UNLESS this device has completed at least one
    ///      successful pull for `profileName` (durably recorded). This is the single most
    ///      important guard in this method: with the old profileName/localProfileId key
    ///      bug, a device could hold a valid server version, read local through the wrong
    ///      key, get `[]`, and push a wipe that looked entirely legitimate. A device that
    ///      has never seen the server's state cannot tell "genuinely no groups" from
    ///      "read through the wrong key" — refusing to push in that state is the only
    ///      thing that would have stopped the account-wide wipe.
    ///   3. If nothing has changed since the last CONFIRMED push (base snapshot, mirrors
    ///      `collectDirtyPodcastSettings`), the push is skipped entirely — no push means
    ///      no chance of pushing a stale or truncated local read.
    ///
    /// **`allowEmpty`** is sent `true` only when `ManageGroupsView.deleteGroups` recorded
    /// a durable "user deliberately emptied the list" flag for `localProfileId` — never
    /// asserted by this routine push on its own. See `GroupsSyncCapable.syncGroups`.
    ///
    /// **`baseVersion`** carries the last `groupsVersion` this device observed. A 409
    /// `version_conflict` whose body lists groups re-merges from that list directly (no
    /// second GET). One whose list is empty, null or absent is not a read: the pull mark is
    /// dropped and the pull below confirms it, so nothing is removed or recorded, and nothing
    /// is pushed, until a read lands. A 409 `empty_replace_refused` is not a read either:
    /// its version is not saved, and it falls through to the pull below so the server's
    /// groups can be adopted instead of retried as a wipe.
    ///
    /// **Assignments.** Once the groups are confirmed this cycle (the pull applied, or a `version_conflict` body re-merged)
    /// and not cancelled, `syncGroupAssignmentsPullMergePush` syncs which group each show is in. A failed or skipped groups
    /// step skips it: the local group list it validates against is then not known to be the server's.
    ///
    /// - Parameters:
    ///   - profileName: The **wire** identifier — the server partitions `podcast_groups`
    ///     on it, and collapses `""`/`"yourpodssync"`/`"yourpodspro"` to one partition
    ///     shared with web. Comes from `proProfileName`.
    ///   - localProfileId: The **local storage** identifier — `settingsManager.activeProfileId`,
    ///     a `UUID().uuidString`. Every group writer keys UserDefaults by this.
    ///     These two are structurally never equal; using one for both roles loaded a key
    ///     nothing writes, pushed `[]` into a destructive full replace, and wiped every
    ///     group on the account on every sync (fixed).
    ///   - account: The account (`SettingsManager.activeSyncAccount`) the groups state is claimed for, read by the caller on the
    ///     same side of any await as `profileName` and `localProfileId`. Nil reads it now.
    ///   - client: A `GroupsSyncCapable` — normally `YourPodsProClient`, or a spy in tests.
    func syncGroupsPushThenPull(profileName: String, localProfileId: String, account: SettingsManager.SyncAccount? = nil,
                                client: some GroupsSyncCapable) async {
        // Group sync is Pro in both directions, and since
        // a server update both `POST /groups/sync` and `GET /groups` answer 402 to a
        // free account. The pull is skipped too: without the push before it,
        // `applyServerGroups` would lay the server's copy over a local edit it was
        // never sent. Nothing is lost — local groups are untouched and still differ
        // from the confirmed-push base, so the first Pro sync pushes them.
        // A profile switch cancels the sync before it changes the profile: a cancelled sync claims nothing, so it
        // never drops the state of an account it will not sync.
        guard !Task.isCancelled else {
            logger.info("Groups: sync cancelled before '\(profileName)' was claimed — nothing read, pushed or dropped")
            return
        }
        // Before any of the groups base, version or pull mark is read: another account's are never used for this one.
        guard claimGroupsState(profileName: profileName, localProfileId: localProfileId,
                               account: account ?? settingsManager?.activeSyncAccount ?? .unscoped) else { return }

        if settingsManager?.proSyncWritesBlocked == true {
            logger.info("Groups: sync skipped for '\(profileName)' — this account's tier does not include group sync; local groups stay as they are")
            return
        }

        // A read before the push, in two cases. A read that fails, cannot be decoded or is cancelled ends the cycle: nothing is
        // pushed blind.
        //   - This device has never completed a full read of this account's list (the server
        //     requires the client to pull first). A push without `baseVersion` is an
        //     unconditional full replace on the server, so a first push from a device that never read the list would replace
        //     every folder on the account. The read is applied as a complete read (adopt, absence, fold), marks the pull and
        //     records its version, which the push below then carries.
        //   - A genre folder automatic filing made here, never pushed, may have a twin of the same name on the server: the read
        //     folds it in (`foldGenreFolders`), so the push never creates the duplicate. On a device that has read before, this
        //     read confirms nothing else: it records no version, no completed pull and no seen ids, and adopts no other group,
        //     so the push keeps its own base version and a server change since the last pull still answers `version_conflict`.
        // A fold that fails ends the cycle too, so the folder made here never goes out as a second folder.
        let neverRead = !hasCompletedGroupsPull(profileName: profileName)
        var firstReadThisCycle = false
        var mayFold = false
        if case .loaded(let groups) = PodcastGroup.loadGroupsChecked(forProfileId: localProfileId) {
            mayFold = !foldableGenreFolders(in: groups, profileId: localProfileId, profileName: profileName).isEmpty
        }
        if neverRead || mayFold {
            do {
                guard let response = try await client.getGroups(profileName: profileName) else {
                    logger.warning("Groups: the read before the push to '\(profileName)' could not be decoded — nothing is pushed this cycle")
                    return
                }
                guard !Task.isCancelled else {
                    logger.info("Groups: cancelled during the read before the push — nothing recorded")
                    return
                }
                let fold: GenreFoldOutcome
                if neverRead {
                    fold = applyCompleteGroupsRead(response.groups, profileName: profileName, localProfileId: localProfileId)
                    // As after a conflict body: the deliberate-empty intent is re-derived from the merged list.
                    reconcileGroupsDeliberatelyEmptied(profileId: localProfileId)
                    markGroupsPullCompleted(profileName: profileName)
                    if let version = response.groupsVersion { saveGroupsVersion(version, profileName: profileName) }
                    logger.info("Groups: first read of '\(profileName)' on this device, before any push: \(response.groups.count) group(s), version \(response.groupsVersion.map(String.init) ?? "none")")
                } else {
                    fold = foldGenreFolders(into: response.groups, profileName: profileName, localProfileId: localProfileId)
                }
                guard fold != .failed else {
                    logger.warning("Groups: a genre folder made here could not adopt the server's folder of its name — nothing is pushed this cycle, so it never goes out as a second folder")
                    return
                }
                if neverRead {
                    firstReadThisCycle = true
                    // When this device now holds exactly what the server does, that list is the confirmed base: there is
                    // nothing to push, and an empty account is not answered with an empty full replace.
                    let held = buildGroupsForSync(profileId: localProfileId)
                    if held.sorted(by: { $0.id < $1.id }) == response.groups.sorted(by: { $0.id < $1.id }) {
                        saveGroupsBase(held, profileName: profileName)
                    }
                }
            } catch let error as YourPodsProError where error.isSubscriptionRequired {
                settingsManager?.recordProVerdict(isPro: false)
                logger.info("Groups read answered 402 — this account is not Pro; no group request until the tier verdict changes")
                return
            } catch {
                logger.warning("Groups: the read before the push to '\(profileName)' failed — nothing is pushed this cycle: \(error.localizedDescription)")
                return
            }
        }

        // A cancel that lands after the read's own gate (a background expiry while the read is applied) stops the push and the
        // pull after it. A read that landed stays applied and recorded.
        guard !Task.isCancelled else {
            logger.info("Groups: cancelled before the push to '\(profileName)' — nothing pushed this cycle")
            return
        }

        let isCorrupt: Bool
        let localGroups: [PodcastGroup]
        switch PodcastGroup.loadGroupsChecked(forProfileId: localProfileId) {
        case .corrupt:
            isCorrupt = true
            localGroups = []
            logger.error("Groups: guard fired — local store for profile '\(localProfileId)' failed to decode; refusing to push this cycle (a corrupt blob must never be read as \"no groups\"). Pull will still run so a valid server copy can self-heal it.")
        case .notFound:
            isCorrupt = false
            localGroups = []
        case .loaded(let groups):
            isCorrupt = false
            localGroups = groups
        }

        let proGroups = localGroups.map { group in
            ProGroup(id: group.id, name: group.name, sortOrder: group.sortOrder, iconName: group.iconName, colorHex: group.colorHex)
        }

        let hasPulledBefore = hasCompletedGroupsPull(profileName: profileName)
        let base = loadGroupsBase(profileName: profileName)
        let isDirty = base != proGroups
        let deliberatelyEmptied = groupsDeliberatelyEmptied(profileId: localProfileId)

        var skipPull = false
        var groupsConfirmedByPush = false
        var pushSent = false
        var confirmingConflict = false

        if isCorrupt {
            // Logged above — push withheld this cycle, pull still runs below.
        } else if proGroups.isEmpty && !hasPulledBefore {
            logger.warning("Groups: guard fired — refusing to push an empty group list to '\(profileName)' from a device that has not completed a group pull for this profile yet")
        } else if !isDirty && !deliberatelyEmptied {
            logger.debug("Groups: no local change since the last confirmed push to '\(profileName)' — skipping push")
        } else {
            pushSent = true
            do {
                let outcome = try await client.syncGroups(
                    profileName: profileName,
                    groups: proGroups,
                    baseVersion: loadGroupsVersion(profileName: profileName),
                    allowEmpty: deliberatelyEmptied
                )
                // A sync cancelled while the request was in flight (background expiry, a profile switch) writes nothing
                // after it. The base stays unconfirmed, so the next sync pushes again.
                guard !Task.isCancelled else {
                    logger.info("Groups: cancelled during the push to '\(profileName)' — nothing recorded")
                    return
                }
                switch outcome {
                case .success(let version):
                    saveGroupsBase(proGroups, profileName: profileName)
                    if let version { saveGroupsVersion(version, profileName: profileName) }
                    if deliberatelyEmptied { clearGroupsDeliberatelyEmptied(profileId: localProfileId) }
                    logger.info("Groups pushed: \(proGroups.count) group(s) → server '\(profileName)'")
                case .versionConflict(let version, let serverGroups?) where !serverGroups.isEmpty:
                    logger.warning("Groups push conflict on '\(profileName)': server is at version \(version) — re-merging from the conflict body instead of a second GET")
                    saveGroupsVersion(version, profileName: profileName)
                    applyCompleteGroupsRead(serverGroups, profileName: profileName, localProfileId: localProfileId)
                    reconcileGroupsDeliberatelyEmptied(profileId: localProfileId)
                    markGroupsPullCompleted(profileName: profileName)
                    skipPull = true
                    groupsConfirmedByPush = true
                case .versionConflict(let version, let serverGroups):
                    // Not a read: an older server answers a failed read-back with an empty list,
                    // and a body with no list says nothing. The version this device holds is stale, and what
                    // the server holds is unknown, so the pull mark is dropped before the read below: until a read lands,
                    // the next sync reads before it pushes. Nothing is removed, and the conflict's version is not saved.
                    logger.warning("Groups push conflict on '\(profileName)': server is at version \(version) but the body \(serverGroups == nil ? "has no group list" : "lists no groups") — not a read; confirming with GET /groups before anything is recorded")
                    clearGroupsPullCompleted(profileName: profileName)
                    confirmingConflict = true
                case .emptyReplaceRefused(_, let count):
                    // Not a read: nothing is removed and its version is not saved. The pull below is the read.
                    logger.error("Groups push refused on '\(profileName)': server holds \(count) group(s) and this push omitted allowEmpty — pulling to adopt the server's groups instead of retrying the wipe")
                }
            } catch let error as YourPodsProError where error.isSubscriptionRequired {
                settingsManager?.recordProVerdict(isPro: false)
                logger.info("Groups push answered 402 — this account is not Pro; not re-sent until the tier verdict changes")
                return
            } catch {
                logger.error("Groups push failed: \(error.localizedDescription) — skipping pull to avoid overwriting local state with a stale server view")
                return
            }
        }

        if skipPull {
            // The conflict body was the groups pull: the groups are confirmed for this cycle.
            if groupsConfirmedByPush {
                await syncGroupAssignmentsPullMergePush(profileName: profileName, localProfileId: localProfileId, client: client)
            }
            return
        }

        if firstReadThisCycle && !pushSent {
            // The first read was this cycle's pull, and nothing has been written since: the groups are confirmed.
            await syncGroupAssignmentsPullMergePush(profileName: profileName, localProfileId: localProfileId, client: client)
            return
        }

        guard !Task.isCancelled else {
            logger.info("Groups: cancelled before the pull from '\(profileName)' — nothing read")
            return
        }
        do {
            if let response = try await client.getGroups(profileName: profileName) {
                guard !Task.isCancelled else {
                    logger.info("Groups: cancelled during the pull from '\(profileName)' — not applied")
                    return
                }
                applyCompleteGroupsRead(response.groups, profileName: profileName, localProfileId: localProfileId)
                markGroupsPullCompleted(profileName: profileName)
                if let version = response.groupsVersion {
                    saveGroupsVersion(version, profileName: profileName)
                }
                // As after a conflict body: the deliberate-empty intent is re-derived from the merged list.
                if confirmingConflict { reconcileGroupsDeliberatelyEmptied(profileId: localProfileId) }
                logger.info("Groups pull confirmed: server returned \(response.groups.count) group(s) for '\(profileName)'")
                await syncGroupAssignmentsPullMergePush(profileName: profileName, localProfileId: localProfileId, client: client)
            } else {
                logger.warning("Groups: the pull from '\(profileName)' could not be decoded — nothing applied or recorded")
            }
        } catch let error as YourPodsProError where error.isSubscriptionRequired {
            settingsManager?.recordProVerdict(isPro: false)
            logger.info("Groups pull answered 402 — this account is not Pro; no group request until the tier verdict changes")
        } catch {
            // Pull failure is non-fatal — local state is already correct after the push
            logger.warning("Groups pull failed (non-fatal — local state preserved): \(error.localizedDescription)")
        }
    }

    /// Merges a complete read of the server's group list (a decoded `GET /groups`, or a `version_conflict` body that lists
    /// groups) and records the ids it holds, so the next complete read can tell a folder deleted elsewhere from one made here
    /// (`applyServerGroups`'s `seenBefore`). With no record for this account (the first read after the update, or after an
    /// account change) nothing is removed, and this read seeds it.
    ///
    /// A conflict body with an empty or absent list never reaches here: it is not a read, and
    /// `syncGroupsPushThenPull` confirms it with a `GET /groups`. An empty decoded GET is the server's word, and is applied as one.
    ///
    /// Returns how the fold of the genre folders made here went (`foldGenreFolders`).
    @discardableResult
    private func applyCompleteGroupsRead(_ serverGroups: [ProGroup], profileName: String,
                                         localProfileId: String) -> GenreFoldOutcome {
        let seen = loadGroupsSeen(profileId: localProfileId, profileName: profileName)
        applyServerGroups(serverGroups, profileId: localProfileId, seenBefore: seen ?? [])
        let serverIds = Set(serverGroups.map(\.id))
        saveGroupsSeen(serverIds, profileId: localProfileId, profileName: profileName)
        // A genre folder the server now holds is the server's; one it does not may still fold into a twin this read shows.
        let created = automaticGroupFolders(forProfileId: localProfileId)
        let held = Set(PodcastGroup.loadGroups(forProfileId: localProfileId).map(\.id))
        let stillOpen = created.filter { !serverIds.contains($0.key) && held.contains($0.key) }
        if stillOpen.count != created.count { saveAutomaticGroupFolders(stillOpen, forProfileId: localProfileId) }
        return foldGenreFolders(into: serverGroups, profileName: profileName, localProfileId: localProfileId)
    }

    // MARK: - Groups Sync: genre folders adopt the server's folder of the same name

    /// The genre folders of `groups` automatic filing created here (`fileShows`) that no push has sent (not in the groups base)
    /// and no read has shown (not in the seen record), still under the name filing gave them. Only these may adopt the
    /// server's folder of the same name: a folder a person made or renamed is never merged by name.
    private func foldableGenreFolders(in groups: [PodcastGroup], profileId: String, profileName: String) -> [PodcastGroup] {
        let created = automaticGroupFolders(forProfileId: profileId)
        guard !created.isEmpty else { return [] }
        let known = (loadGroupsSeen(profileId: profileId, profileName: profileName) ?? [])
            .union((loadGroupsBase(profileName: profileName) ?? []).map(\.id))
        return groups.filter { created[$0.id] == $0.name && !known.contains($0.id) }
    }

    /// Folds each foldable genre folder into the server's group of the same exact name (the rule agreed
    /// with the server): when `serverGroups` holds more than one, the lowest id (`PodcastGroup.serverIdPrecedes`). Its
    /// shows and starter markers move to that group, which is added here if this device does not hold it yet (never twice),
    /// and the folder made here is removed, so no push ever carries it. A server group this device deleted (in the base or the
    /// seen record, gone from the local list) is not a target. Only for the active profile, and never once cancelled.
    ///
    /// Returns `.failed` when a foldable folder may still be held but could not be folded (the profile changed, the sync was
    /// cancelled, the folders could not be read, or a save failed): the caller then pushes nothing this cycle, so the folder
    /// made here never goes out as a second folder of that name.
    @discardableResult
    private func foldGenreFolders(into serverGroups: [ProGroup], profileName: String, localProfileId: String) -> GenreFoldOutcome {
        guard !automaticGroupFolders(forProfileId: localProfileId).isEmpty else { return .nothingToFold }
        guard activeProfileId == localProfileId, !Task.isCancelled,
              case .loaded(let original) = PodcastGroup.loadGroupsChecked(forProfileId: localProfileId) else {
            logger.info("Groups: genre folders not folded — the profile changed, the sync was cancelled, or the folders could not be read")
            return .failed
        }
        let candidates = foldableGenreFolders(in: original, profileId: localProfileId, profileName: profileName)
        guard !candidates.isEmpty else { return .nothingToFold }
        let localIds = Set(original.map(\.id))
        let deletedHere = (loadGroupsSeen(profileId: localProfileId, profileName: profileName) ?? [])
            .union((loadGroupsBase(profileName: profileName) ?? []).map(\.id))
            .subtracting(localIds)
        var targets: [String: ProGroup] = [:]
        for candidate in candidates {
            // The exact stored name, byte for byte (Swift `==` would also match a canonically equivalent spelling), and the
            // lowest id in the contract's order.
            let twins = serverGroups.filter {
                $0.name.utf8.elementsEqual(candidate.name.utf8) && $0.id != candidate.id && !deletedHere.contains($0.id)
            }
            if let target = twins.min(by: { PodcastGroup.serverIdPrecedes($0.id, $1.id) }) { targets[candidate.id] = target }
        }
        guard !targets.isEmpty else { return .nothingToFold }

        // The server's groups first, so no show ever names a group this device does not hold.
        var withTargets = original
        var addedIds = localIds
        for target in targets.values where !addedIds.contains(target.id) {
            addedIds.insert(target.id)
            withTargets.append(PodcastGroup(id: target.id, name: target.name, sortOrder: target.sortOrder,
                                            iconName: target.iconName, colorHex: target.colorHex))
        }
        if withTargets.count != original.count, !PodcastGroup.saveGroups(withTargets, forProfileId: localProfileId) {
            logger.error("Groups: could not save the server's folder a genre folder made here adopts — nothing folded")
            return .failed
        }

        let priorMarkers = automaticGroupAssignments(forProfileId: localProfileId)
        var markers = priorMarkers
        for (url, placement) in priorMarkers {
            if let target = targets[placement.groupId] { markers[url] = AutomaticGroupAssignment(groupId: target.id, id: placement.id) }
        }
        let moves = subscriptions.compactMap { show -> (show: Podcast, from: String, to: String)? in
            guard let from = show.groupId, let target = targets[from] else { return nil }
            return (show, from, target.id)
        }
        saveAutomaticGroupAssignments(markers, forProfileId: localProfileId)
        for move in moves { move.show.groupId = move.to }
        do {
            try saveContext()
        } catch {
            for move in moves { move.show.groupId = move.from }
            saveAutomaticGroupAssignments(priorMarkers, forProfileId: localProfileId)
            PodcastGroup.saveGroups(original, forProfileId: localProfileId)
            logger.error("Groups: could not save the shows of a genre folder adopting the server's — nothing folded: \(error.localizedDescription)")
            return .failed
        }

        // The shows are in the server's folder now; the folder made here is still held until this save lands. Its record entry
        // stays with it, so the next read folds it again (it is empty by then) instead of letting it go out as a second folder.
        guard PodcastGroup.saveGroups(withTargets.filter { targets[$0.id] == nil }, forProfileId: localProfileId) else {
            groupLibraryDidChange()
            logger.error("Groups: the shows moved to the server's folder, but the genre folder made here could not be removed — it stays foldable, and nothing is pushed this cycle")
            return .failed
        }
        saveAutomaticGroupFolders(automaticGroupFolders(forProfileId: localProfileId).filter { targets[$0.key] == nil },
                                  forProfileId: localProfileId)
        groupLibraryDidChange()
        logger.info("⟦groups⟧ \(targets.count) genre folder(s) made here adopted the server's folder of the same name; \(moves.count) show(s) moved")
        return .folded
    }

    /// How `foldGenreFolders` went.
    enum GenreFoldOutcome: Equatable {
        /// No folder made here was foldable into a group the read holds.
        case nothingToFold
        case folded
        /// A foldable folder may still be held: nothing may be pushed this cycle.
        case failed
    }

    private static func automaticGroupFoldersKey(profileId: String) -> String { "automaticGroupFolders_\(profileId)" }

    /// Folder id → the name automatic filing created it under, for the folders `fileShows` created on its own.
    private func automaticGroupFolders(forProfileId profileId: String) -> [String: String] {
        guard let data = UserDefaults.standard.data(forKey: Self.automaticGroupFoldersKey(profileId: profileId)) else { return [:] }
        return (try? JSONDecoder().decode([String: String].self, from: data)) ?? [:]
    }

    private func saveAutomaticGroupFolders(_ folders: [String: String], forProfileId profileId: String) {
        let key = Self.automaticGroupFoldersKey(profileId: profileId)
        if folders.isEmpty {
            UserDefaults.standard.removeObject(forKey: key)
        } else if let data = try? JSONEncoder().encode(folders) {
            UserDefaults.standard.set(data, forKey: key)
        }
    }

    // MARK: - Groups Sync: confirmed-push base + pull/version/intent bookkeeping

    /// The group ids the last complete read of `profileName`'s list held, for this local profile and the account it was read
    /// under. Only a read fills it: a push the server accepted is not a read, so a folder pushed but never yet read back is
    /// never removed by absence.
    private struct GroupsSeenRecord: Codable {
        let account: String?
        let ids: [String]
    }

    /// The account `claimGroupsState` claimed the groups state for in the running groups sync: the
    /// seen record is read and written for that same account, never one read live after an await.
    @ObservationIgnored private var claimedGroupsAccount: String?

    private static func groupsSeenKey(profileId: String, profileName: String) -> String {
        "groupsSeenFromServer_\(profileId)_\(profileName)"
    }
    private static func groupsSeenPrefix(profileId: String) -> String { "groupsSeenFromServer_\(profileId)_" }

    /// Nil when nothing is recorded, the record does not decode, or it was read under another account
    /// (`SettingsManager.activeSyncAccount`, the Firebase UID): each reads as "no record", which removes nothing.
    private func loadGroupsSeen(profileId: String, profileName: String) -> Set<String>? {
        guard let data = UserDefaults.standard.data(forKey: Self.groupsSeenKey(profileId: profileId, profileName: profileName)) else {
            return nil
        }
        guard let record = try? JSONDecoder().decode(GroupsSeenRecord.self, from: data) else {
            logger.warning("Groups: the record of folders seen from '\(profileName)' does not decode — read as no record, which removes nothing")
            return nil
        }
        guard record.account == claimedGroupsAccount else {
            logger.debug("Groups: the record of folders seen from '\(profileName)' was read under another account — read as no record")
            return nil
        }
        return Set(record.ids)
    }

    private func saveGroupsSeen(_ ids: Set<String>, profileId: String, profileName: String) {
        let record = GroupsSeenRecord(account: claimedGroupsAccount, ids: ids.sorted())
        guard let data = try? JSONEncoder().encode(record) else { return }
        UserDefaults.standard.set(data, forKey: Self.groupsSeenKey(profileId: profileId, profileName: profileName))
    }

    private static func groupsBaseKey(profileName: String) -> String { "groupsBase_\(profileName)" }
    private static func groupsPullCompletedKey(profileName: String) -> String { "groupsPullCompleted_\(profileName)" }
    private static func groupsVersionKey(profileName: String) -> String { "groupsVersion_\(profileName)" }
    private static let groupsStateOwnerPrefix = "groupsStateOwner_"
    private static func groupsStateOwnerKey(profileName: String) -> String { "\(groupsStateOwnerPrefix)\(profileName)" }

    /// Which account (`SettingsManager.activeSyncAccount`: the Firebase UID) and local profile the groups base,
    /// version and pull mark of a wire profile were written for. Those three are keyed by the wire name, which every account on
    /// the device shares.
    private struct GroupsStateOwner: Codable, Equatable {
        let account: String?
        let profileId: String
    }

    /// Makes the groups base, version and pull mark of `profileName` describe the active account and `localProfileId`, as
    /// `SettingsManager.claimProfileBase` does for the settings base. Another owner's state is dropped,
    /// never merged: this device has then never read this account's list, so the next push waits for a full read
    /// (`syncGroupsPushThenPull`). State with no owner (written before this build) is adopted, so an existing listener keeps
    /// its version, and a deletion made here and not yet pushed still goes out.
    ///
    /// Answers false, claiming and dropping nothing, while the account's Firebase UID cannot be read: whose state
    /// this is cannot be told then, and the sync stops before any request.
    private func claimGroupsState(profileName: String, localProfileId: String, account: SettingsManager.SyncAccount) -> Bool {
        guard account != .unavailable else {
            logger.notice("Groups: sync skipped for '\(profileName)' — the account's Firebase UID cannot be read; nothing read, pushed or dropped")
            return false
        }
        claimedGroupsAccount = account.key
        let key = Self.groupsStateOwnerKey(profileName: profileName)
        let owner = GroupsStateOwner(account: account.key, profileId: localProfileId)
        let stored = UserDefaults.standard.data(forKey: key)
        if let stored, (try? JSONDecoder().decode(GroupsStateOwner.self, from: stored)) == owner { return true }
        if stored != nil {
            removeGroupsState(profileName: profileName)
            logger.info("Groups: the groups state of '\(profileName)' belonged to another account or profile — dropped; the next push waits for a full read")
        }
        guard let data = try? JSONEncoder().encode(owner) else { return true }
        UserDefaults.standard.set(data, forKey: key)
        return true
    }

    private func removeGroupsState(profileName: String) {
        for key in [Self.groupsBaseKey(profileName: profileName), Self.groupsVersionKey(profileName: profileName),
                    Self.groupsPullCompletedKey(profileName: profileName)] {
            UserDefaults.standard.removeObject(forKey: key)
        }
    }

    /// Removes the groups state, and its owner record, of every wire profile `profileId` owns.
    private func removeGroupsStateOwned(byProfileId profileId: String) {
        let defaults = UserDefaults.standard
        for key in defaults.dictionaryRepresentation().keys where key.hasPrefix(Self.groupsStateOwnerPrefix) {
            guard let data = defaults.data(forKey: key),
                  let owner = try? JSONDecoder().decode(GroupsStateOwner.self, from: data),
                  owner.profileId == profileId else { continue }
            removeGroupsState(profileName: String(key.dropFirst(Self.groupsStateOwnerPrefix.count)))
            defaults.removeObject(forKey: key)
        }
    }
    private static func groupsDeliberatelyEmptiedKey(profileId: String) -> String { "groupsDeliberatelyEmptied_\(profileId)" }

    /// The `[ProGroup]` this device last had the server accept for `profileName`.
    /// `nil` means "never confirmed a push" — treated as dirty (there is nothing
    /// to compare against, so a push must be allowed to establish a baseline).
    private func loadGroupsBase(profileName: String) -> [ProGroup]? {
        guard let data = UserDefaults.standard.data(forKey: Self.groupsBaseKey(profileName: profileName)),
              let decoded = try? JSONDecoder().decode([ProGroup].self, from: data) else {
            return nil
        }
        return decoded
    }

    private func saveGroupsBase(_ groups: [ProGroup], profileName: String) {
        guard let data = try? JSONEncoder().encode(groups) else { return }
        UserDefaults.standard.set(data, forKey: Self.groupsBaseKey(profileName: profileName))
    }

    /// Whether this device has completed at least one successful group PULL for
    /// `profileName` — the durable record guard (a) in `syncGroupsPushThenPull`
    /// consults before ever allowing an empty push.
    private func hasCompletedGroupsPull(profileName: String) -> Bool {
        UserDefaults.standard.bool(forKey: Self.groupsPullCompletedKey(profileName: profileName))
    }

    private func markGroupsPullCompleted(profileName: String) {
        UserDefaults.standard.set(true, forKey: Self.groupsPullCompletedKey(profileName: profileName))
    }

    /// Drops the pull mark, so the next sync reads the list before it pushes: after a conflict that was not a read, the
    /// version this device holds is stale and what the server holds is unknown.
    private func clearGroupsPullCompleted(profileName: String) {
        UserDefaults.standard.removeObject(forKey: Self.groupsPullCompletedKey(profileName: profileName))
    }

    /// Last known groups CAS version for `profileName`, sent as `baseVersion` on
    /// the next push. `NSNumber` bridging mirrors `PlayerManager.lastKnownQueueVersion`
    /// — `UserDefaults` has no native `Int64` accessor.
    private func loadGroupsVersion(profileName: String) -> Int64? {
        (UserDefaults.standard.object(forKey: Self.groupsVersionKey(profileName: profileName)) as? NSNumber)?.int64Value
    }

    private func saveGroupsVersion(_ version: Int64, profileName: String) {
        UserDefaults.standard.set(NSNumber(value: version), forKey: Self.groupsVersionKey(profileName: profileName))
    }

    /// Whether the user just performed the specific act of deleting their last
    /// remaining group (`ManageGroupsView.deleteGroups`) — the only legitimate
    /// source of `allowEmpty: true`. Read-only peek; callers that act on the
    /// value are responsible for clearing or reconciling it afterward.
    private func groupsDeliberatelyEmptied(profileId: String) -> Bool {
        UserDefaults.standard.bool(forKey: Self.groupsDeliberatelyEmptiedKey(profileId: profileId))
    }

    /// Record that the user explicitly emptied their group list for `profileId`.
    /// Called by `ManageGroupsView.deleteGroups` when a delete takes the list from
    /// non-empty to empty. Consumed and cleared by the next successful push.
    func recordGroupsDeliberatelyEmptied(profileId: String) {
        UserDefaults.standard.set(true, forKey: Self.groupsDeliberatelyEmptiedKey(profileId: profileId))
    }

    private func clearGroupsDeliberatelyEmptied(profileId: String) {
        UserDefaults.standard.removeObject(forKey: Self.groupsDeliberatelyEmptiedKey(profileId: profileId))
    }

    /// After a version-conflict re-merge, the flag must be RE-DERIVED from the
    /// merged local state, never carried forward — it is a property of the
    /// original user action, not a sticky field on the request. If the merge
    /// brought any group back (e.g. the conflicting server state already had
    /// groups this device didn't know about), the list is no longer empty and the
    /// deliberate-empty intent no longer describes it.
    private func reconcileGroupsDeliberatelyEmptied(profileId: String) {
        guard groupsDeliberatelyEmptied(profileId: profileId) else { return }
        if !PodcastGroup.loadGroups(forProfileId: profileId).isEmpty {
            clearGroupsDeliberatelyEmptied(profileId: profileId)
        }
    }

    // MARK: - Groups Sync: which folder a show is in ("Assignments — the second writer")

    /// Profile-scoped metadata for an automatic starter awaiting its first confirmed group sync. The ID
    /// distinguishes a new filing that may happen while an earlier assignment push for the same feed is in flight.
    private struct AutomaticGroupAssignment: Codable, Equatable {
        let groupId: String
        let id: UUID
    }

    private static func automaticGroupAssignmentsKey(profileId: String) -> String {
        "automaticGroupAssignments_\(profileId)"
    }

    private func automaticGroupAssignments(forProfileId profileId: String) -> [String: AutomaticGroupAssignment] {
        guard let data = UserDefaults.standard.data(forKey: Self.automaticGroupAssignmentsKey(profileId: profileId)) else { return [:] }
        return (try? JSONDecoder().decode([String: AutomaticGroupAssignment].self, from: data)) ?? [:]
    }

    private func saveAutomaticGroupAssignments(_ entries: [String: AutomaticGroupAssignment], forProfileId profileId: String) {
        let key = Self.automaticGroupAssignmentsKey(profileId: profileId)
        if entries.isEmpty {
            UserDefaults.standard.removeObject(forKey: key)
        } else if let data = try? JSONEncoder().encode(entries) {
            UserDefaults.standard.set(data, forKey: key)
        }
    }

    private func clearAutomaticGroupAssignments(forProfileId profileId: String,
                                                matching: (String, AutomaticGroupAssignment) -> Bool) {
        let entries = automaticGroupAssignments(forProfileId: profileId)
        let remaining = entries.filter { !matching($0.key, $0.value) }
        if remaining.count != entries.count {
            saveAutomaticGroupAssignments(remaining, forProfileId: profileId)
        }
    }

    private static func groupAssignmentsBaseKey(profileId: String, profileName: String) -> String {
        "groupAssignmentsBase_\(profileId)_\(profileName)"
    }
    private static func groupAssignmentsBasePrefix(profileId: String) -> String { "groupAssignmentsBase_\(profileId)_" }
    private static func groupAssignmentsDeliberatelyEmptiedKey(profileId: String) -> String {
        "groupAssignmentsDeliberatelyEmptied_\(profileId)"
    }
    /// The folders a person deleted, whose assignment rows the server may still hold (`recordGroupsDeletedByUser`).
    private static func groupAssignmentsDeletedGroupsKey(profileId: String) -> String {
        "groupAssignmentsDeletedGroups_\(profileId)"
    }

    /// The groups the last settled assignments sync left this local profile's subscribed shows in, for this wire profile, or
    /// nil before the first.
    private func loadGroupAssignmentsBase(profileId: String, profileName: String) -> [String: String]? {
        guard let data = UserDefaults.standard.data(forKey: Self.groupAssignmentsBaseKey(profileId: profileId, profileName: profileName)) else {
            return nil
        }
        guard let base = try? JSONDecoder().decode([String: String].self, from: data) else {
            logger.warning("Group assignments: the saved base for '\(profileName)' does not decode — merging as a first sync (the server's group wins a collision)")
            return nil
        }
        return base
    }

    private func saveGroupAssignmentsBase(_ base: [String: String], profileId: String, profileName: String) {
        guard let data = try? JSONEncoder().encode(base) else { return }
        UserDefaults.standard.set(data, forKey: Self.groupAssignmentsBaseKey(profileId: profileId, profileName: profileName))
    }

    private enum GroupAssignmentEmptyIntent: Equatable {
        case legacy
        case action(UUID)
    }

    private func groupAssignmentEmptyIntent(profileId: String) -> GroupAssignmentEmptyIntent? {
        let defaults = UserDefaults.standard
        let key = Self.groupAssignmentsDeliberatelyEmptiedKey(profileId: profileId)
        if let recorded = defaults.string(forKey: key), let id = UUID(uuidString: recorded) { return .action(id) }
        return defaults.bool(forKey: key) ? .legacy : nil
    }

    private func clearGroupAssignmentsDeliberatelyEmptied(profileId: String) {
        UserDefaults.standard.removeObject(forKey: Self.groupAssignmentsDeliberatelyEmptiedKey(profileId: profileId))
    }

    private func groupAssignmentsDeletedGroups(profileId: String) -> Set<String> {
        UserDefaults.standard.data(forKey: Self.groupAssignmentsDeletedGroupsKey(profileId: profileId))
            .flatMap { try? JSONDecoder().decode([String].self, from: $0) }
            .map(Set.init) ?? []
    }

    private func clearGroupAssignmentsDeletedGroups(profileId: String) {
        UserDefaults.standard.removeObject(forKey: Self.groupAssignmentsDeletedGroupsKey(profileId: profileId))
    }

    /// Keeps only `remaining` of the recorded deletions: removed, not rewritten empty, once none is left.
    private func keepGroupAssignmentsDeletedGroups(_ remaining: Set<String>, profileId: String) {
        guard !remaining.isEmpty, let data = try? JSONEncoder().encode(remaining.sorted()) else {
            clearGroupAssignmentsDeletedGroups(profileId: profileId)
            return
        }
        UserDefaults.standard.set(data, forKey: Self.groupAssignmentsDeletedGroupsKey(profileId: profileId))
    }

    /// The server's rows as feed URL → group: an ungrouped row is absent, and a repeated URL (the server keys by URL, so it
    /// sends none) takes the last.
    private static func assignmentMap(_ rows: [ProGroupAssignment]) -> [String: String] {
        Dictionary(rows.compactMap { row in row.groupId.map { (row.podcastUrl, $0) } }, uniquingKeysWith: { _, last in last })
    }

    /// `rows` limited to the groups this device holds: the part of the server's set the merge reads.
    private static func rowsOnKnownGroups(_ rows: [String: String], known: Set<String>) -> [String: String] {
        rows.filter { known.contains($0.value) }
    }

    /// Pull which group each show is in, merge it with this device's, adopt what the merge changes here, and push the result
    /// when it differs from the server. Runs only past a confirmed groups pull, and only for an account that may sync groups
    /// (the caller returned early otherwise).
    ///
    /// - **Pull first, always.** The push is a full replace: it needs the pulled `assignmentsVersion` as `baseVersion`, and a
    ///   push built before the pull would erase another device's assignments. A pull that fails, answers nothing or carries no
    ///   version ends the step.
    /// - **Merge** with `GroupAssignmentMerge`, against the groups this device holds *now* (the groups step has just applied
    ///   the server's) and the base the last settled sync saved.
    /// - **Push only a difference.** The comparison is against the server's rows for groups this device holds: a row this
    ///   device cannot hold would otherwise count as a difference, and pushing it away is not a reason to push (rule 4 drops
    ///   it from any push that happens for another reason).
    /// - **`allowEmpty`** is derived here, per push: set only when the set to push is empty and `setGroupFromUser` recorded
    ///   that a person ungrouped the last grouped show. An empty set without the flag is not sent.
    /// - **A `version_conflict`** re-merges from the refusal body (no second GET) and pushes once more with its version; a
    ///   second one stops until the next sync. A refusal for an empty replace, or a body over the server's cap, is not retried.
    ///
    /// The base (the merged set, for subscribed shows) is saved only when the server provably holds the merged set (a push it
    /// accepted, or one it already matched). The one earlier write is the groups the merge adopted from the server, onto a base
    /// that already exists (`recordAdoptions`).
    ///
    /// A group list that fails to decode ends the step, as it ends the groups push. A group id this profile does not hold is
    /// left on the show (`Podcast.groupId` is shared by every profile), and is never named in a push.
    /// Every write and push is gated on `Task.isCancelled`.
    private func syncGroupAssignmentsPullMergePush(profileName: String, localProfileId: String, client: some GroupsSyncCapable) async {
        // The groups step never reads a corrupt group list as "no groups", and neither may this one: with nothing known, every
        // show's group would read as another profile's folder. `.notFound` is a profile with no groups, and is read as such.
        let known: Set<String>
        switch PodcastGroup.loadGroupsChecked(forProfileId: localProfileId) {
        case .corrupt:
            logger.warning("Group assignments: this profile's group list failed to decode — nothing is merged or pushed this cycle")
            return
        case .notFound:
            known = []
        case .loaded(let groups):
            known = Set(groups.map(\.id))
        }

        // A folder a person deleted here that the groups step found the server still holds (another device edited it, so the
        // groups push conflicted and its body kept the folder) is not deleted: `known` holds it again. Its record entry is
        // spent here, where that is learned, whatever the rest of this cycle does. The shows `deleteGroups` ungrouped are filed
        // in it again, from the base: the ungroup was the deletion, not an edit, and left as it is the merge below would read
        // it as one and remove the folder's rows. With the base value restored they are "not edited here", so the merge takes
        // the server's value for each (the same folder, or wherever the other device put it).
        let recordedDeletions = groupAssignmentsDeletedGroups(profileId: localProfileId)
        let keptByServer = recordedDeletions.intersection(known)
        if !keptByServer.isEmpty, activeProfileId == localProfileId {
            guard !Task.isCancelled else { return }
            if let base = loadGroupAssignmentsBase(profileId: localProfileId, profileName: profileName) {
                let ungrouped = subscriptions.filter { $0.groupId == nil && base[$0.url].map(keptByServer.contains) == true }
                for show in ungrouped { show.groupId = base[show.url] }
                if !ungrouped.isEmpty {
                    do {
                        try saveContext()
                        groupLibraryDidChange()
                    } catch {
                        logger.error("Group assignments: could not save the re-filed shows of a folder the server kept: \(error.localizedDescription)")
                    }
                    logger.info("Group assignments: \(ungrouped.count) show(s) re-filed in a deleted folder the server kept")
                }
            }
            keepGroupAssignmentsDeletedGroups(recordedDeletions.subtracting(keptByServer), profileId: localProfileId)
        }

        let response: ProGroupAssignmentsResponse?
        do {
            response = try await client.getGroupAssignments(profileName: profileName)
        } catch {
            logger.warning("Group assignments: pull failed (non-fatal — nothing is pushed): \(error.localizedDescription)")
            return
        }
        guard !Task.isCancelled, activeProfileId == localProfileId else {
            logger.info("Group assignments: cancelled or profile changed during the pull — not applied")
            return
        }
        guard let response, let pulledVersion = response.assignmentsVersion else {
            logger.warning("Group assignments: the pull carried no assignmentsVersion — nothing is merged or pushed (a push must echo a pulled version)")
            return
        }

        let (subscribed, local) = currentSubscribedGroups()
        let base = loadGroupAssignmentsBase(profileId: localProfileId, profileName: profileName)
        let serverRows = Self.assignmentMap(response.assignments)
        func automaticAssignments(for urls: Set<String>) -> [String: AutomaticGroupAssignment] {
            automaticGroupAssignments(forProfileId: localProfileId).filter { urls.contains($0.key) }
        }
        let automatic = automaticAssignments(for: subscribed)
        let emptyIntent = groupAssignmentEmptyIntent(profileId: localProfileId)

        let merged = GroupAssignmentMerge.merge(local: local, base: base, server: serverRows,
                                                subscribed: subscribed, knownGroupIds: known,
                                                automaticGroups: automatic.mapValues(\.groupId))
        /// The rows of `rows` that name a folder a person deleted here (and this device no longer holds): the server keeps them
        /// as orphans unless this push takes them away, which only the person's deletion warrants.
        let deletedFolders = recordedDeletions.subtracting(known)
        func orphanRows(in rows: [String: String]) -> [String: String] { rows.filter { deletedFolders.contains($0.value) } }
        /// Whether the deletion is what empties the set: every row the server holds names a folder the person deleted here. A row
        /// on some other folder this profile does not hold, which nobody deleted here, is not the person's to wipe.
        func deletionEmptiesIt(_ rows: [String: String]) -> Bool {
            !rows.isEmpty && orphanRows(in: rows).count == rows.count
        }
        /// The server held each value the merge just adopted, so the base can say so before the sync settles: a push that
        /// then fails must not leave the base naming the old group, or the next merge reads the adoption as an edit made
        /// here. Only onto a base that exists: after a first merge there is none, and a partial one would turn the first-merge
        /// rule into "missing means ungrouped" for every show the merge did not touch.
        func recordAdoptions(_ changes: [GroupAssignmentMerge.LocalChange]) {
            guard var advanced = base, !Task.isCancelled else { return }
            for change in changes { advanced[change.podcastUrl] = change.groupId }
            saveGroupAssignmentsBase(advanced, profileId: localProfileId, profileName: profileName)
        }

        if !merged.localChanges.isEmpty {
            guard !Task.isCancelled else { return }
            applyGroupChanges(merged.localChanges)
            do {
                try saveContext()
                groupLibraryDidChange()
            } catch {
                logger.error("Group assignments: could not save the merged groups — nothing is pushed: \(error.localizedDescription)")
                return
            }
            logger.info("Group assignments: \(merged.localChanges.count) show(s) changed group to match the merge")
            recordAdoptions(merged.localChanges)
        }

        /// The server now holds `desired`: what it says about this profile's shows is the base of the next merge. Rows for
        /// shows this profile does not subscribe to are the server's to keep, not an agreement: a base that held them would
        /// read a show that arrives later (a feed that failed to fetch, a web subscription one sync behind) as ungrouped
        /// here, and the next push would remove the folder the web gave it.
        func settle(_ desired: [String: String], subscribed: Set<String>, automatic: [String: AutomaticGroupAssignment],
                    emptyIntent: GroupAssignmentEmptyIntent?) {
            guard !Task.isCancelled, activeProfileId == localProfileId else { return }
            saveGroupAssignmentsBase(desired.filter { subscribed.contains($0.key) }, profileId: localProfileId, profileName: profileName)
            // While a push awaited its response, a listener could have ungrouped the last show.
            if groupAssignmentEmptyIntent(profileId: localProfileId) == emptyIntent {
                clearGroupAssignmentsDeliberatelyEmptied(profileId: localProfileId)
            }
            clearGroupAssignmentsDeletedGroups(profileId: localProfileId)
            if !automatic.isEmpty {
                clearAutomaticGroupAssignments(forProfileId: localProfileId) { url, placement in
                    // A folder created during the GET wasn't confirmed by this cycle's groups step.
                    known.contains(placement.groupId) && automatic[url] == placement
                }
            }
        }

        guard merged.desired != Self.rowsOnKnownGroups(serverRows, known: known) || !orphanRows(in: serverRows).isEmpty else {
            settle(merged.desired, subscribed: subscribed, automatic: automatic, emptyIntent: emptyIntent)
            logger.debug("Group assignments: the merge equals the server's — nothing to push")
            return
        }

        guard let first = await pushGroupAssignments(merged.desired, baseVersion: pulledVersion, profileName: profileName,
                                                     localProfileId: localProfileId, deletionEmptiesIt: deletionEmptiesIt(serverRows),
                                                     client: client) else { return }
        switch first {
        case .success:
            settle(merged.desired, subscribed: subscribed, automatic: automatic, emptyIntent: emptyIntent)
            logger.info("Group assignments pushed: \(merged.desired.count) row(s) → server '\(profileName)'")
        case .versionConflict(let conflictVersion, let conflictRows):
            logger.warning("Group assignments push conflict on '\(profileName)': server is at version \(conflictVersion) — re-merging from the conflict body")
            guard !Task.isCancelled else { return }
            // Merge again from what this device held before the first merge: a show the first merge moved to the server's
            // group is the server's value, not an edit made here, and the body may have moved it again. The push was a
            // suspension point, so the shows are read again: one the person moved while it was in flight keeps their move,
            // and is not reverted.
            let bodyRows = Self.assignmentMap(conflictRows)
            let (nowSubscribed, nowGroups) = currentSubscribedGroups()
            var leftByFirstMerge = local
            for change in merged.localChanges { leftByFirstMerge[change.podcastUrl] = change.groupId }
            let retryAutomatic = automaticAssignments(for: nowSubscribed)
            let retryEmptyIntent = groupAssignmentEmptyIntent(profileId: localProfileId)
            // A listener can reaffirm the displayed folder without changing its ID. Their action clears
            // the starter marker, so the retry must keep their choice instead of restoring the starter.
            let movedMeanwhile = Set(nowSubscribed.filter {
                nowGroups[$0] != leftByFirstMerge[$0] || retryAutomatic[$0] != automatic[$0]
            })
            var remergeLocal: [String: String] = [:]
            for url in nowSubscribed {
                if let group = movedMeanwhile.contains(url) ? nowGroups[url] : local[url] { remergeLocal[url] = group }
            }
            let remerged = GroupAssignmentMerge.merge(local: remergeLocal, base: base, server: bodyRows,
                                                      subscribed: nowSubscribed, knownGroupIds: known,
                                                      automaticGroups: retryAutomatic.mapValues(\.groupId))
            let reverts = merged.localChanges
                .filter { !movedMeanwhile.contains($0.podcastUrl) }
                .map { GroupAssignmentMerge.LocalChange(podcastUrl: $0.podcastUrl, groupId: local[$0.podcastUrl]) }
            applyGroupChanges(reverts + remerged.localChanges)
            do {
                try saveContext()
                if !reverts.isEmpty || !remerged.localChanges.isEmpty { groupLibraryDidChange() }
            } catch {
                logger.error("Group assignments: could not save the re-merged groups — nothing is pushed: \(error.localizedDescription)")
                return
            }
            recordAdoptions(remerged.localChanges)
            guard remerged.desired != Self.rowsOnKnownGroups(bodyRows, known: known) || !orphanRows(in: bodyRows).isEmpty else {
                settle(remerged.desired, subscribed: nowSubscribed, automatic: retryAutomatic, emptyIntent: retryEmptyIntent)
                logger.debug("Group assignments: the re-merge equals the conflict body — nothing to push")
                return
            }
            guard let second = await pushGroupAssignments(remerged.desired, baseVersion: conflictVersion, profileName: profileName,
                                                          localProfileId: localProfileId, deletionEmptiesIt: deletionEmptiesIt(bodyRows),
                                                          client: client) else { return }
            switch second {
            case .success:
                settle(remerged.desired, subscribed: nowSubscribed, automatic: retryAutomatic, emptyIntent: retryEmptyIntent)
                logger.info("Group assignments pushed after a conflict: \(remerged.desired.count) row(s) → server '\(profileName)'")
            case .versionConflict:
                logger.warning("Group assignments push conflicted twice on '\(profileName)' — stopping until the next sync")
            case .emptyReplaceRefused(_, let count):
                logger.error("Group assignments push refused on '\(profileName)': it would have deleted \(count) row(s) — not retried")
            case .notSentBodyTooLarge(let bytes):
                logger.error("Group assignments not sent: \(bytes) bytes is over the server's cap — not retried")
            }
        case .emptyReplaceRefused(_, let count):
            logger.error("Group assignments push refused on '\(profileName)': it would have deleted \(count) row(s) and allowEmpty was not set — not retried")
        case .notSentBodyTooLarge(let bytes):
            logger.error("Group assignments not sent: \(bytes) bytes is over the server's cap — not retried")
        }
    }

    /// The feed URLs this profile subscribes to, and the group each is in (ungrouped shows are absent), as they are now.
    private func currentSubscribedGroups() -> (subscribed: Set<String>, groups: [String: String]) {
        var groups: [String: String] = [:]
        for show in subscriptions { if let groupId = show.groupId { groups[show.url] = groupId } }
        return (Set(subscriptions.map(\.url)), groups)
    }

    /// Writes `changes` to the subscribed shows they name. In-memory only: the caller saves. Reads `subscriptions` as it is
    /// now, because the push that may precede a second call is a suspension point.
    private func applyGroupChanges(_ changes: [GroupAssignmentMerge.LocalChange]) {
        let byUrl = Dictionary(subscriptions.map { ($0.url, $0) }, uniquingKeysWith: { first, _ in first })
        for change in changes {
            guard let show = byUrl[change.podcastUrl], show.groupId != change.groupId else { continue }
            show.groupId = change.groupId
        }
    }

    /// One `POST /groups/assignments/sync`. Returns nil when nothing was sent, the request failed, or the sync was cancelled
    /// while it was in flight: in each case the caller writes nothing more.
    private func pushGroupAssignments(
        _ desired: [String: String],
        baseVersion: Int64,
        profileName: String,
        localProfileId: String,
        deletionEmptiesIt: Bool,
        client: some GroupsSyncCapable
    ) async -> GroupAssignmentsSyncOutcome? {
        guard !Task.isCancelled, activeProfileId == localProfileId else { return nil }
        // The flag describes an empty set only: a set with rows in it is not the person's emptying. A person's deletion of the
        // folders that held every row the server has is the other act that makes an empty set intended; both are re-derived
        // for each push, never carried over from the one before.
        let deliberatelyEmptied = groupAssignmentEmptyIntent(profileId: localProfileId) != nil
        if !desired.isEmpty && deliberatelyEmptied { clearGroupAssignmentsDeliberatelyEmptied(profileId: localProfileId) }
        let allowEmpty = desired.isEmpty && (deliberatelyEmptied || deletionEmptiesIt)
        guard !desired.isEmpty || allowEmpty else {
            logger.warning("Group assignments: guard fired — the merged set is empty and no person ungrouped the last show; not sending an empty replace to '\(profileName)'")
            return nil
        }
        let rows = desired.sorted { $0.key < $1.key }.map { ProGroupAssignment(podcastUrl: $0.key, groupId: $0.value) }
        let outcome: GroupAssignmentsSyncOutcome
        do {
            outcome = try await client.syncGroupAssignments(profileName: profileName, assignments: rows,
                                                            baseVersion: baseVersion, allowEmpty: allowEmpty)
        } catch {
            logger.error("Group assignments push failed: \(error.localizedDescription)")
            return nil
        }
        guard !Task.isCancelled, activeProfileId == localProfileId else {
            logger.info("Group assignments: cancelled or profile changed during the push to '\(profileName)' — nothing recorded")
            return nil
        }
        return outcome
    }

    /// Maximum number of concurrent RSS feed fetches.
    /// Balances speed vs memory/network pressure.
    private static let maxConcurrentFetches = 10

    /// How many fetched feeds to commit in one background write.
    ///
    /// Feed results used to be held until every fetch finished and then applied in a
    /// single write at the end. When a `BGAppRefreshTask` expired mid-refresh — routine
    /// on a library too large to finish inside the ~30-second budget — the cancellation
    /// gate discarded every one of them: bytes downloaded, nothing saved, and the
    /// orchestrator then skipped episode-action sync on the way out. Sync appeared to
    /// work whenever the user was watching and silently no-op in the background.
    ///
    /// Committing as the fetch window drains means an expiry costs at most this many
    /// feeds instead of all of them. Each transaction is also shorter, which is the
    /// safer shape under suspension regardless.
    private static let feedApplyBatchSize = 10

    /// How many existing unplayed episodes to back-fill when a podcast has
    /// auto-download enabled but no explicit `autoDownloadEpisodeLimit`.
    /// Mirrors the back-catalog restraint of `autoQueueExistingEpisodes`.
    static let defaultAutoDownloadExistingLimit = 3

    // MARK: - Per-Podcast Settings Sync

    /// Apply per-podcast setting overrides from the server to local Podcast models.
    /// Matches by podcastUrl and merges server payload into local settings using
    /// the `PodcastSettings.fromServerPayload()` mapping.
    ///
    /// **Important:** Podcasts with existing local overrides are skipped because
    /// the push-then-pull flow already sent them to the server. Applying stale
    /// server data on top would clobber the user's local edits (e.g. autopilot
    /// changes that haven't been reflected by the server yet).
    /// Podcasts without local overrides still receive server settings, enabling
    /// cross-device adoption (e.g. settings changed on the web player).
    ///
    /// - Parameter profileName: when given, the modelled keys on which this device and the server now agree are
    ///   added to the confirmed-push record. A value taken from the server is not something this device changed, so
    ///   the next push must not echo it back: a web edit made between this pull and that push would be overwritten
    ///   by the stale copy. A key where the local value beat the server's stays out of the record, so it
    ///   is still dirty and goes out.
    ///
    /// - Parameter pushedThisCycle: what this cycle's PATCH just wrote. A key in it is never taken back from the pull that
    ///   follows: the answer may predate the write, and the key is a local decision just made.
    ///
    /// - Parameter firstPullStrategy: set when this is the account's first full pull on this device (`claimPodcastSettingsBase`):
    ///   The sync rules with an empty base. A key only the server holds a readable value for
    ///   is adopted; a key both hold is settled by this strategy (`.serverWins`/`.ask` take the server's value, `.deviceWins`
    ///   keeps the device's); a key only the device holds keeps its value, which the push after this pull sends (after an
    ///   account switch it is carried from the other account instead, and recorded unsent:
    ///   `recordPodcastSettingsCarriedFromAnotherAccount`). Nothing is cleared. Nil for every later pull.
    func applyPerPodcastOverridesFromServer(
        _ overrides: [ProPodcastSetting],
        profileName: String? = nil,
        pushedThisCycle: [(podcastUrl: String, payload: [String: AnyCodableValue])] = [],
        firstPullStrategy: SyncStrategy? = nil
    ) {
        var agreed: [String: [String: AnyCodableValue]] = [:]
        var forgotten: [String: Set<String>] = [:]
        // First pull only: the device's own value for a key the server holds unreadably, recorded so no push rewrites it.
        var leftAlone: [String: [String: AnyCodableValue]] = [:]
        // What this device last had the server accept: a key whose local value still equals it is not a local decision.
        let confirmed = profileName.map { loadPodcastSettingsBase(profileName: $0) } ?? [:]
        // Record entries carried from another account and never sent (`recordPodcastSettingsCarriedFromAnotherAccount`).
        var carried = profileName.map { loadCarriedPodcastSettings(profileName: $0) } ?? [:]
        let carriedBefore = carried
        defer {
            if let profileName {
                for (url, values) in leftAlone { agreed[url, default: [:]].merge(values) { current, _ in current } }
                recordPodcastSettingsAgreement(agreed, forgetting: forgotten, profileName: profileName)
                if carried != carriedBefore { saveCarriedPodcastSettings(carried, profileName: profileName) }
            }
        }
        for override in overrides {
            guard let podcast = subscriptions.first(where: { $0.url == override.podcastUrl }) else {
                continue
            }
            // A carried key the account now holds (another of its devices set it) is the account's from here on.
            if let mine = carried[override.podcastUrl] {
                let kept = mine.filter { override.resolvedPayload[$0.key] == nil }
                carried[override.podcastUrl] = kept.isEmpty ? nil : kept
            }
            // Compared as this build reads it: a web fraction rounded, an unreadable skip value left out (07.2).
            let remote = PodcastSettings.comparablePayload(override.resolvedPayload)
            defer {
                let own = PodcastSettingsPushPayload.ownPayload(of: podcast.effectiveSettings)
                let matching = remote.filter { key, value in
                    PodcastSettings.syncedWireKeys.contains(key) && PodcastSettingsPushPayload.valuesEqual(own[key], value)
                }
                if !matching.isEmpty { agreed[podcast.url] = matching }
            }
            let serverSettings = PodcastSettings.fromServerPayload(override.resolvedPayload)
            if podcast.effectiveSettings.hasOverrides {
                // Field-level merge: local overrides win for fields the user set,
                // server values fill in fields not set locally (cross-device adoption).
                // e.g. user set skipIntro on phone, web set skipOutro → both survive.
                //
                // Except a key this device has not changed since the server last accepted it (local equals the
                // confirmed-push record): that is not a local decision, so the server's value wins, a deletion included
                // (the sync contract client rule 2: "local unchanged since base → adopt remote"). Before, the merge kept
                // the local value whenever one was set, so the device stayed at 30 while the web said 45 and, being clean,
                // never pushed it either: a silent divergence for good. A dirty key keeps the local value and pushes.
                var local = podcast.effectiveSettings
                if profileName != nil {
                    let pushed = confirmed[podcast.url] ?? [:]
                    let justWritten = Set(pushedThisCycle.filter { $0.podcastUrl == podcast.url }.flatMap { $0.payload.keys })
                    let own = PodcastSettingsPushPayload.ownPayload(of: local)
                    // A value this build cannot read is not a server-side clear: keep the local value, push nothing for it.
                    let unreadable = PodcastSettings.unreadableKeys(in: override.resolvedPayload)
                    var adopting = Set<String>()
                    if let firstPullStrategy {
                        for key in PodcastSettings.syncedWireKeys {
                            // A value this build cannot read is never rewritten, under any strategy: the device
                            // keeps its own, and it is recorded as settled so the push after this pull leaves the key alone.
                            if unreadable.contains(key) {
                                if let mine = own[key] { leftAlone[podcast.url, default: [:]][key] = mine }
                                continue
                            }
                            guard let remoteValue = remote[key],
                                  !PodcastSettingsPushPayload.valuesEqual(own[key], remoteValue) else { continue }
                            // A word this build does not know is held as the account's, under any strategy, as the global merge
                            // holds one: the show reads its default, and nothing is pushed over the word.
                            if PodcastSettings.isOutOfVocabulary(remoteValue, forWireKey: key) {
                                adopting.insert(key)
                                continue
                            }
                            // With an empty base, through the one resolver the global merge uses: a key only the
                            // account holds is adopted; a key both hold is a conflict (`.serverWins`/`.ask` take the account's
                            // value, `.deviceWins` keeps the device's, which the push after this pull then sends).
                            let resolved = SettingsManager.resolveSettingKey(key: key, base: nil, local: own[key], remote: remoteValue,
                                                                             hasRemote: true, strategy: firstPullStrategy)
                            if PodcastSettingsPushPayload.valuesEqual(resolved.merged, remoteValue) { adopting.insert(key) }
                        }
                    }
                    for key in PodcastSettings.syncedWireKeys where firstPullStrategy == nil {
                        // Never pushed, or pushed by an older build with the value unknown (`.null`): not provably clean.
                        guard !justWritten.contains(key), !unreadable.contains(key),
                              let confirmedValue = pushed[key], confirmedValue != .null,
                              let localValue = own[key],
                              PodcastSettingsPushPayload.valuesEqual(confirmedValue, localValue),
                              !PodcastSettingsPushPayload.valuesEqual(localValue, remote[key]) else { continue }
                        // A record entry carried from another account was never sent, so the account lacking the key is not
                        // the account deleting it: only an explicit `null` deletes here, and the value stays.
                        if remote[key] == nil,
                           let carriedValue = carried[podcast.url]?[key],
                           PodcastSettingsPushPayload.valuesEqual(carriedValue, confirmedValue) { continue }
                        adopting.insert(key)
                        // Forget the record entry when the server dropped the key, or holds a word this build cannot read.
                        // Left in place, the cleared key would read as a clear of this device's own and the next push
                        // would send a `null`, which on this endpoint deletes the word another client wrote.
                        if remote[key] == nil || PodcastSettings.isOutOfVocabulary(remote[key], forWireKey: key) {
                            forgotten[podcast.url, default: []].insert(key)
                        }
                    }
                    if !adopting.isEmpty {
                        local = PodcastSettingsPushPayload.clearing(adopting, in: local)
                        logger.debug("Per-podcast settings: \(adopting.sorted().joined(separator: ",")) changed on the server and not here — taking the server's value for \(podcast.url)")
                    }
                }
                let merged = local.merging(serverSettings: serverSettings)
                // Assign only on genuine change — Core Data re-writes a row
                // for ANY setter call, so an identical re-merge during a no-change
                // sync re-pull is pure WAL churn.
                setIfChanged(podcast, \.effectiveSettings, merged)
                logger.debug("Per-podcast settings: field-level merge for \(podcast.url)")
            } else {
                // No local overrides — adopt server settings wholesale
                var merged = serverSettings
                if let existingExtras = podcast.settings?.serverExtras {
                    for (key, value) in existingExtras where merged.serverExtras[key] == nil {
                        merged.serverExtras[key] = value
                    }
                }
                setIfChanged(podcast, \.effectiveSettings, merged)
            }
        }
    }

    /// Collect what each podcast has to PATCH: the keys this device changed since the server last accepted a push
    /// (by value), plus an explicit `null` for each key it cleared. A podcast with nothing to say is left out.
    /// Returns an array of (podcastUrl, payload) tuples in server key format.
    func collectDirtyPodcastSettings(profileName: String) -> [(podcastUrl: String, payload: [String: AnyCodableValue])] {
        let lastPushed = pruningUnsubscribed(loadPodcastSettingsBase(profileName: profileName),
                                             profileName: profileName)
        var result: [(podcastUrl: String, payload: [String: AnyCodableValue])] = []
        for podcast in subscriptions {
            let payload = PodcastSettingsPushPayload.forPush(
                current: PodcastSettingsPushPayload.ownPayload(of: podcast.effectiveSettings),
                lastPushed: lastPushed[podcast.url] ?? [:],
                clearable: PodcastSettings.syncedWireKeys
            )
            guard !payload.isEmpty else { continue }
            result.append((podcastUrl: podcast.url, payload: payload))
        }
        return result
    }

    /// Record what the server accepted, so a later push can say only what changed and a later clear can be named.
    ///
    /// Commits the payload that was **captured and sent**, never a re-read of
    /// current state: a setting the user changed while the PATCH was in flight
    /// has to stay dirty and go out next cycle. A key sent as `null` is dropped
    /// from the record rather than remembered — the server has deleted it, so
    /// there is nothing left to clear.
    func commitPodcastSettingsPush(
        _ items: [(podcastUrl: String, payload: [String: AnyCodableValue])],
        profileName: String
    ) {
        guard !items.isEmpty else { return }
        var base = loadPodcastSettingsBase(profileName: profileName)
        for item in items {
            var pushed = base[item.podcastUrl] ?? [:]
            for (key, value) in item.payload {
                if case .null = value { pushed.removeValue(forKey: key) } else { pushed[key] = value }
            }
            base[item.podcastUrl] = pushed.isEmpty ? nil : pushed
        }
        savePodcastSettingsBase(base, profileName: profileName)
        // What the account has now been sent (a value, or a clear) is no longer carried from another account.
        var carried = loadCarriedPodcastSettings(profileName: profileName)
        guard !carried.isEmpty else { return }
        for item in items {
            guard let mine = carried[item.podcastUrl] else { continue }
            let kept = mine.filter { item.payload[$0.key] == nil }
            carried[item.podcastUrl] = kept.isEmpty ? nil : kept
        }
        saveCarriedPodcastSettings(carried, profileName: profileName)
    }

    /// After the account's first full pull that follows another account's record being dropped (by the server's
    /// rules, values carried from another account are never pushed): every value still dirty then is one only the
    /// device holds, carried from that account. Each goes into this account's confirmed-push record at its local value WITHOUT
    /// being sent, and is remembered as carried, so it is not dirty (a change made on this account goes out sparse as usual, and
    /// a value set back to exactly the carried one sends nothing), and a later pull in which the account still lacks it does not
    /// clear it (`applyPerPodcastOverridesFromServer`). Covers every subscribed show, also one the page did not list.
    func recordPodcastSettingsCarriedFromAnotherAccount(profileName: String) {
        var carried = loadCarriedPodcastSettings(profileName: profileName)
        var base = loadPodcastSettingsBase(profileName: profileName)
        var count = 0
        for item in collectDirtyPodcastSettings(profileName: profileName) {
            // Right after a first pull the record holds only agreed values, so nothing here is a clear; a `null` is never kept.
            let values = item.payload.filter { $0.value != .null }
            guard !values.isEmpty else { continue }
            base[item.podcastUrl, default: [:]].merge(values) { _, mine in mine }
            carried[item.podcastUrl, default: [:]].merge(values) { _, mine in mine }
            count += values.count
        }
        guard count > 0 else { return }
        savePodcastSettingsBase(base, profileName: profileName)
        saveCarriedPodcastSettings(carried, profileName: profileName)
        logger.info("Per-podcast settings: kept \(count) value(s) carried from another account on this device for '\(profileName)', unsent")
    }

    private static func podcastSettingsCarriedKey(profileName: String) -> String {
        "proPodcastSettingsCarriedFromAnotherAccount_\(profileName)"
    }

    private func loadCarriedPodcastSettings(profileName: String) -> [String: [String: AnyCodableValue]] {
        guard let data = UserDefaults.standard.data(forKey: Self.podcastSettingsCarriedKey(profileName: profileName)) else { return [:] }
        return (try? JSONDecoder().decode([String: [String: AnyCodableValue]].self, from: data)) ?? [:]
    }

    private func saveCarriedPodcastSettings(_ carried: [String: [String: AnyCodableValue]], profileName: String) {
        let key = Self.podcastSettingsCarriedKey(profileName: profileName)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        guard !carried.isEmpty, let data = try? encoder.encode(carried) else {
            UserDefaults.standard.removeObject(forKey: key)
            return
        }
        UserDefaults.standard.set(data, forKey: key)
    }

    /// Adds values the server holds and this device now holds too to the confirmed-push record, so the next push does
    /// not send them back. Never adds a key the record did not hold with a different value than the device has.
    private func recordPodcastSettingsAgreement(
        _ agreed: [String: [String: AnyCodableValue]],
        forgetting forgotten: [String: Set<String>] = [:],
        profileName: String
    ) {
        guard !agreed.isEmpty || !forgotten.isEmpty else { return }
        var base = loadPodcastSettingsBase(profileName: profileName)
        for (url, values) in agreed {
            var known = base[url] ?? [:]
            for (key, value) in values { known[key] = value }
            base[url] = known
        }
        // A key the server no longer holds is no longer something this device pushed: forgetting it keeps the next push from
        // announcing a clear the server has already made.
        for (url, keys) in forgotten {
            var known = base[url] ?? [:]
            for key in keys { known.removeValue(forKey: key) }
            base[url] = known.isEmpty ? nil : known
        }
        savePodcastSettingsBase(base, profileName: profileName)
    }

    // MARK: - Per-podcast settings: the delta cursor

    /// What `GET /settings/profile/podcasts` last answered, and the shows this device had when that answer was applied.
    private struct PodcastSettingsCursor: Codable {
        /// The answer's `timestamp`, exactly as received: an opaque string, never parsed or reformatted.
        let timestamp: String
        /// The URLs of the subscribed shows the answer was applied to.
        let coveredPodcastUrls: [String]
        /// When the last pull that went out without `since` was made, on this device's clock. Nil says nothing is known, and
        /// the next pull is full. This is ours: it is never compared with, or derived from, the server's `timestamp`.
        let fullPullAt: Date?
    }

    /// A delta is trusted for this long. The server's cursor is the newest `updated_at` it delivered, and `updated_at` is the
    /// writing transaction's start time, so a row that commits behind the stamp of an earlier read is
    /// skipped for good. The pull of everything on every sync used to heal that; a full pull once a day bounds it.
    private static let podcastSettingsFullPullInterval: TimeInterval = 24 * 60 * 60

    /// Per local profile and per wire profile, like the group assignments base: each wire profile is a separate server
    /// document with its own `updated_at` clock.
    private static func podcastSettingsCursorKey(localProfileId: String, profileName: String) -> String {
        "podcastSettingsCursor_\(localProfileId)_\(profileName)"
    }
    private static func podcastSettingsCursorPrefix(profileId: String) -> String { "podcastSettingsCursor_\(profileId)_" }

    /// The `since` for the next per-podcast settings pull, or nil when it has to be a full one.
    ///
    /// A delta lists only the rows the server changed after the cursor, so it can stand in for a full pull only for shows
    /// the cursor has already seen. A show it never covered (subscribed on the web, restored, re-added) may hold overrides
    /// written long before the cursor, which no delta delivers: the pull is full until a cursor has covered it. It is also
    /// full when the last full pull is a day old or more, or unknown, or in the future (the clock moved back).
    func podcastSettingsSince(localProfileId: String, profileName: String, now: Date = Date()) -> String? {
        let key = Self.podcastSettingsCursorKey(localProfileId: localProfileId, profileName: profileName)
        guard let data = UserDefaults.standard.data(forKey: key) else { return nil }
        guard let cursor = try? JSONDecoder().decode(PodcastSettingsCursor.self, from: data) else {
            logger.warning("Per-podcast settings: the saved delta cursor for '\(profileName)' does not decode — pulling in full")
            return nil
        }
        guard let fullPullAt = cursor.fullPullAt,
              (0 ..< Self.podcastSettingsFullPullInterval).contains(now.timeIntervalSince(fullPullAt)) else {
            logger.info("Per-podcast settings: the last full pull for '\(profileName)' is a day old or unknown — pulling in full")
            return nil
        }
        let covered = Set(cursor.coveredPodcastUrls)
        let uncovered = subscriptions.filter { !covered.contains($0.url) }.count
        guard uncovered == 0 else {
            logger.info("Per-podcast settings: \(uncovered) subscribed show(s) are new to the delta cursor — pulling in full")
            return nil
        }
        return cursor.timestamp
    }

    /// Stores the cursor an answer carried, against the shows subscribed now (call it right after applying that answer,
    /// with nothing awaited in between). A nil `timestamp` removes the cursor: the old one would claim a window this answer
    /// did not bring. `afterFullPull` says the request went out without `since`: that stamps `now` as the last full pull,
    /// and a delta pull carries the stored stamp forward, never resetting it.
    func recordPodcastSettingsCursor(_ timestamp: String?, afterFullPull: Bool, localProfileId: String, profileName: String, now: Date = Date()) {
        let key = Self.podcastSettingsCursorKey(localProfileId: localProfileId, profileName: profileName)
        let fullPullAt = afterFullPull
            ? now
            : UserDefaults.standard.data(forKey: key).flatMap { try? JSONDecoder().decode(PodcastSettingsCursor.self, from: $0) }?.fullPullAt
        guard let timestamp,
              let data = try? JSONEncoder().encode(PodcastSettingsCursor(timestamp: timestamp, coveredPodcastUrls: subscriptions.map(\.url),
                                                                         fullPullAt: fullPullAt)) else {
            UserDefaults.standard.removeObject(forKey: key)
            return
        }
        UserDefaults.standard.set(data, forKey: key)
    }

    /// Removes every per-podcast settings cursor of a local profile, one per wire profile, so that the next pull is full.
    /// Removed, never zeroed.
    private func removePodcastSettingsCursors(profileId: String) {
        let prefix = Self.podcastSettingsCursorPrefix(profileId: profileId)
        for key in UserDefaults.standard.dictionaryRepresentation().keys where key.hasPrefix(prefix) {
            UserDefaults.standard.removeObject(forKey: key)
        }
    }

    // MARK: - Per-podcast settings: the confirmed-push record

    /// What this device last had the server accept, per podcast, per profile: key to value. A pull adds the values it
    /// showed this device and the server agreeing on (`applyPerPodcastOverridesFromServer`).
    ///
    /// The push diffs against it (`PodcastSettingsPushPayload`): a key goes out only when its value differs, and a key
    /// recorded but no longer set goes out as a null. Keyed by profile because each profile is a separate server
    /// document: a device that has pushed to one has told the other nothing.
    private static func podcastSettingsBaseKey(profileName: String) -> String {
        "proPodcastSettingsBase_\(profileName)"
    }

    private func loadPodcastSettingsBase(profileName: String) -> [String: [String: AnyCodableValue]] {
        var base: [String: [String: AnyCodableValue]] = [:]
        if let data = UserDefaults.standard.data(forKey: Self.podcastSettingsBaseKey(profileName: profileName)) {
            if let decoded = try? JSONDecoder().decode([String: [String: AnyCodableValue]].self, from: data) {
                base = decoded
            } else if let legacy = try? JSONDecoder().decode([String: [String]].self, from: data) {
                // An older build recorded which keys it had pushed, not what it pushed. "Pushed, value unknown" is
                // `.null`, which never equals a value this device holds: the first push after upgrading names each
                // key it still has, once, and a key it no longer has still reads as a clear.
                base = legacy.mapValues { Dictionary(uniqueKeysWithValues: $0.map { ($0, AnyCodableValue.null) }) }
            }
        }
        return forgettingPassthroughEchoes(base, profileName: profileName)
    }

    /// How many `PodcastSettings.promotedFromPassthrough` groups this profile's
    /// record has already been cleaned of.
    private static func podcastSettingsPromotionsKey(profileName: String) -> String {
        "proPodcastSettingsBasePromotions_\(profileName)"
    }

    /// Once per promotion group, per profile: drop the promoted keys from the record.
    ///
    /// An older build recorded them only because it echoed them out of
    /// `serverExtras`; left in place, the first push after upgrading would read
    /// "pushed last time, unset now" and send a null — deleting another device's
    /// choice for a key this device never set. Runs before any push by this build
    /// (every read of the record comes through here), so every entry recorded
    /// afterwards is genuine and a later reset still clears.
    private func forgettingPassthroughEchoes(_ base: [String: [String: AnyCodableValue]],
                                             profileName: String) -> [String: [String: AnyCodableValue]] {
        let groups = PodcastSettings.promotedFromPassthrough
        let applied = UserDefaults.standard.integer(forKey: Self.podcastSettingsPromotionsKey(profileName: profileName))
        guard applied < groups.count else { return base }
        let echoes = Set(groups.dropFirst(applied).joined())
        let cleaned = base.compactMapValues { pushed -> [String: AnyCodableValue]? in
            let kept = pushed.filter { !echoes.contains($0.key) }
            return kept.isEmpty ? nil : kept
        }
        if cleaned != base {
            savePodcastSettingsBase(cleaned, profileName: profileName)
            logger.info("Per-podcast settings: forgot an older build's echoes of \(echoes.sorted()) for '\(profileName)'")
        }
        UserDefaults.standard.set(groups.count, forKey: Self.podcastSettingsPromotionsKey(profileName: profileName))
        return cleaned
    }

    /// The account (`SettingsManager.activeSyncAccount`: the Firebase UID) the confirmed-push record of
    /// `profileName` describes, and whether that account's first full pull is still owed.
    private static func podcastSettingsBaseAccountKey(profileName: String) -> String { "proPodcastSettingsBaseAccount_\(profileName)" }
    private static func podcastSettingsFirstPullOwedKey(profileName: String) -> String { "proPodcastSettingsFirstPullOwed_\(profileName)" }
    /// Set beside the owed key when the claim dropped another account's record, until this account's first full pull lands.
    private static func podcastSettingsFirstPullAfterSwitchKey(profileName: String) -> String {
        "proPodcastSettingsFirstPullAfterSwitch_\(profileName)"
    }

    /// Makes the confirmed-push record of `profileName` describe `account`, and answers whether this account's first full pull
    /// is owed. Every account on a device shares the wire name, so another account's record would read a
    /// value this device still holds as "unchanged here", and the pull would adopt that account's server, a deletion included,
    /// clearing the shared per-show override; and the push could send `null`s derived from it, which delete on this endpoint.
    ///
    /// A device with no record for this account (a fresh device, or another account's record, which is dropped) owes this
    /// account its first full pull, and pulls before its first push:
    /// that pull settles a key both sides hold by `syncConflictStrategy` (after another account's record was dropped, the
    /// account's value wins: `podcastSettingsFirstPullFollowsAccountSwitch`), and the push after it carries only the keys the
    /// device alone holds (none after a switch: those are carried from the other account and never pushed). The legacy migration is the one exception: an existing device with no owner on its record
    /// re-asserts its own changes push-first, as the shipped build did. It is known by a record that holds entries (written by
    /// an earlier build), or by `legacyFirstSyncGuard`, the shipped first-sync guard from before this build
    /// (`SettingsManager.firstSyncGuardPredatesThisBuild`): 26.8 keeps no record, and a Sync-tier device never had one
    /// confirmed. With no account, nothing is scoped.
    ///
    /// `accountChanged`: the global step dropped another account's base since this step last claimed
    /// (`SettingsManager.podcastSettingsAccountChangePending`). The background path runs only the global step, so a listener can
    /// switch before this step ever claimed for the previous account: an unowned record is then that account's, not a legacy
    /// one, and is dropped as another account's record is (post-switch first pull). Checked before the legacy rule.
    func claimPodcastSettingsBase(profileName: String, account: String?, legacyFirstSyncGuard: Bool, accountChanged: Bool = false) -> Bool {
        let owedKey = Self.podcastSettingsFirstPullOwedKey(profileName: profileName)
        guard let account else { return UserDefaults.standard.bool(forKey: owedKey) }
        let ownerKey = Self.podcastSettingsBaseAccountKey(profileName: profileName)
        let owner = UserDefaults.standard.string(forKey: ownerKey)
        guard owner != account else { return UserDefaults.standard.bool(forKey: owedKey) }
        let otherAccounts = owner != nil || accountChanged
        if !otherAccounts && (legacyFirstSyncGuard || !loadPodcastSettingsBase(profileName: profileName).isEmpty) {
            logger.info("Per-podcast settings: '\(profileName)' was synced by an earlier build (a record with no owner, or the legacy first-sync guard) — adopted for this account (legacy migration)")
        } else {
            UserDefaults.standard.removeObject(forKey: Self.podcastSettingsBaseKey(profileName: profileName))
            UserDefaults.standard.removeObject(forKey: Self.podcastSettingsCarriedKey(profileName: profileName))
            UserDefaults.standard.set(true, forKey: owedKey)
            UserDefaults.standard.set(otherAccounts, forKey: Self.podcastSettingsFirstPullAfterSwitchKey(profileName: profileName))
            logger.info("Per-podcast settings: no confirmed-push record for this account on '\(profileName)'\(otherAccounts ? " (another account's was dropped)" : "") — this account's first full pull comes before any push")
        }
        UserDefaults.standard.set(account, forKey: ownerKey)
        return UserDefaults.standard.bool(forKey: owedKey)
    }

    /// Whether the owed first full pull follows the dropping of another account's record (`claimPodcastSettingsBase`), however
    /// many syncs ago: by the server's rules, the account's value wins there for every key both
    /// hold, whatever the strategy, because what the device carries from the other account is not held for this one.
    func podcastSettingsFirstPullFollowsAccountSwitch(profileName: String) -> Bool {
        UserDefaults.standard.bool(forKey: Self.podcastSettingsFirstPullAfterSwitchKey(profileName: profileName))
    }

    /// The first full pull for the account `claimPodcastSettingsBase` claimed for has landed.
    func markPodcastSettingsFirstPullLanded(profileName: String) {
        UserDefaults.standard.removeObject(forKey: Self.podcastSettingsFirstPullOwedKey(profileName: profileName))
        UserDefaults.standard.removeObject(forKey: Self.podcastSettingsFirstPullAfterSwitchKey(profileName: profileName))
    }

    private func savePodcastSettingsBase(_ base: [String: [String: AnyCodableValue]], profileName: String) {
        // Sorted keys so the stored blob is stable for a given record — it is compared by eye in bug reports,
        // not by the code.
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        guard let data = try? encoder.encode(base) else { return }
        UserDefaults.standard.set(data, forKey: Self.podcastSettingsBaseKey(profileName: profileName))
    }

    /// Forgets what the per-podcast settings sync remembers about a show the person has just unsubscribed from, before a sync
    /// can prune it. Left until then, a show subscribed again in between comes back with no overrides while
    /// the confirmed-push record still lists its keys, so the push, which runs before the pull, sends a `null` for each and
    /// deletes the server's; and the delta cursor still lists it as covered, so the next pull is a delta that never delivers
    /// what the web holds for it. The active YourPods profile's record loses the show's entry, and the local profile's cursors
    /// (one per wire profile) lose it from their covered shows. Wrongly forgetting is the safe direction: the next push names
    /// the values it has, and the next pull is a full one.
    private func forgetPodcastSettingsRecord(forUrl url: String) {
        guard let profile = settingsManager?.activeProfile else { return }
        if profile.profileType == .yourpodsPro {
            var base = loadPodcastSettingsBase(profileName: profile.proProfileName)
            if base.removeValue(forKey: url) != nil {
                savePodcastSettingsBase(base, profileName: profile.proProfileName)
            }
        }
        let prefix = Self.podcastSettingsCursorPrefix(profileId: profile.id)
        for key in UserDefaults.standard.dictionaryRepresentation().keys where key.hasPrefix(prefix) {
            guard let data = UserDefaults.standard.data(forKey: key),
                  let cursor = try? JSONDecoder().decode(PodcastSettingsCursor.self, from: data),
                  cursor.coveredPodcastUrls.contains(url) else { continue }
            let trimmed = PodcastSettingsCursor(timestamp: cursor.timestamp,
                                                coveredPodcastUrls: cursor.coveredPodcastUrls.filter { $0 != url },
                                                fullPullAt: cursor.fullPullAt)
            if let encoded = try? JSONEncoder().encode(trimmed) { UserDefaults.standard.set(encoded, forKey: key) }
        }
    }

    /// Forget podcasts this device is no longer subscribed to.
    ///
    /// Without this, unsubscribing and later resubscribing would announce a
    /// clear the user never made: the podcast comes back with no local
    /// overrides, the record still lists the keys from last time, and the push
    /// runs *before* the pull — so the server's settings would be deleted before
    /// this device ever saw them.
    ///
    /// The empty-subscriptions guard is the important half. Pruning against a
    /// list that has not loaded yet would forget everything, and the cost of
    /// wrongly forgetting is a clear that goes unannounced — the bug this record
    /// exists to fix. Wrongly remembering costs the user data on the server, so
    /// when the two are in tension this errs towards remembering.
    private func pruningUnsubscribed(
        _ base: [String: [String: AnyCodableValue]],
        profileName: String
    ) -> [String: [String: AnyCodableValue]] {
        guard !subscriptions.isEmpty, !base.isEmpty else { return base }
        let subscribed = Set(subscriptions.map(\.url))
        let pruned = base.filter { subscribed.contains($0.key) }
        if pruned.count != base.count {
            savePodcastSettingsBase(pruned, profileName: profileName)
            logger.debug("Per-podcast settings: forgot the push record for \(base.count - pruned.count) unsubscribed podcast(s)")
        }
        return pruned
    }

    /// Enable new-episode notifications for all current subscriptions.
    /// Called from the onboarding prompt when the user chooses "All Podcasts."
    /// Only sets `notificationsEnabled` — other Listening Profile settings are preserved.
    func enableNotificationsForAllPodcasts() {
        for podcast in subscriptions {
            podcast.effectiveSettings.notificationsEnabled = true
        }
        modelContext.safeSave()
        logger.info("Bulk-enabled notifications for \(self.subscriptions.count) podcasts")
    }

    
    /// Capture before a refresh suspends. A wired client owns the binding from its installation,
    /// never whichever profile happens to be active when an old operation resumes.
    var discoveryOwnerKey: String? {
        let binding = discoveryProfileBinding
        guard syncClient != nil else { return binding.key }
        guard wiredDiscoveryProfileKey == binding.key else { return nil }
        return wiredDiscoveryOwnerKey
    }

    private var discoveryProfileBinding: (profile: ServerProfile?, id: String?, key: String) {
        let profileID: String?
        let savedProfile: ServerProfile?
        if let settingsManager {
            profileID = settingsManager.activeProfileId
            savedProfile = settingsManager.activeProfile.flatMap { $0.id == profileID ? $0 : nil }
        } else {
            profileID = activeProfileId
            savedProfile = ServerProfile.loadSaved().first { $0.id == profileID }
        }
        return (savedProfile, profileID, EpisodeDiscoveryOwner.key(profile: savedProfile, activeProfileID: profileID))
    }

    func captureDiscoveryLease() -> EpisodeDiscoveryLease? {
        discoveryCoordinator.capture(ownerKey: discoveryOwnerKey)
    }

    /// Await the exact owner's guarded suppression before acknowledging a listener decision.
    /// Reflect committed values only into unchanged, already-held models; no store read occurs on main.
    func suppressDiscoveryForListener(_ targets: [EpisodeDiscoveryTarget], reflectingIn episodes: [Episode] = [],
                                      lease requiredLease: EpisodeDiscoveryLease? = nil,
                                      authorization: AgentCommandAuthorization? = nil) async -> Bool {
        guard let lease = requiredLease ?? captureDiscoveryLease(), !Task.isCancelled,
              authorization?.isCurrent != false,
              discoveryCoordinator.isCurrent(lease), discoveryOwnerKey == lease.ownerKey else {
            logger.info("Listener discovery suppression deferred: binding unavailable or cancelled")
            return false
        }
        let store = syncStore
        var materialized = episodes.filter { $0.modelContext != nil }
        var heldIDs = Set(materialized.map(\.persistentModelID))
        var rowIDs = Set(targets.compactMap(\.episodeID))
        if targets.contains(where: { $0.episodeID == nil }) {
            guard let rows = await store.listenerEpisodeRows(targets), !Task.isCancelled,
                  discoveryCoordinator.isCurrent(lease), discoveryOwnerKey == lease.ownerKey else { return false }
            rowIDs.formUnion(rows.map(\.episodeID))
        }
        // registeredModel returns only a model already known to this context. Never fetch or
        // manufacture a model for a preview/orphan; no matching row is a valid explicit source.
        for id in rowIDs {
            if !heldIDs.contains(id), let cached: Episode = modelContext.registeredModel(for: id) {
                heldIDs.insert(id)
                materialized.append(cached)
            }
        }
        let held = materialized.map { episode in
            (episode: episode, id: episode.persistentModelID, feed: episode.podcastUrl ?? "", guid: episode.guid,
             audio: episode.audioUrl, owner: episode.pendingDiscoveryOwnerKey, data: episode.pendingDiscoveryData)
        }
        do {
            guard authorization?.isCurrent != false,
                  let receipt = try await discoveryCoordinator.withSuppression(lease, resources: targets, operation: {
                guard authorization?.isCurrent != false else { return nil as EpisodeDiscoverySuppressionReceipt? }
                return await store.suppressPendingEpisodeWork(targets, ownerKey: lease.ownerKey, authorization: authorization)
            }), !Task.isCancelled, authorization?.isCurrent != false, discoveryCoordinator.isCurrent(lease) else { return false }
            // Validate the whole held batch before projecting any row. A newer source/event change
            // on main wins; a stale receipt never rolls it back. Staleness already present at entry
            // is refreshed from the actor's exact committed values, not inferred from that UI cache.
            let rowsByID = Dictionary(uniqueKeysWithValues: receipt.rows.map { ($0.episodeID, $0) })
            for value in held {
                guard value.episode.persistentModelID == value.id,
                      (value.episode.podcastUrl ?? "") == value.feed, value.episode.guid == value.guid,
                      value.episode.audioUrl == value.audio,
                      value.episode.pendingDiscoveryOwnerKey == value.owner,
                      value.episode.pendingDiscoveryData == value.data,
                      let row = rowsByID[value.id], row.feedURL == value.feed,
                      row.episodeGUID == value.guid, row.audioURL == value.audio else {
                    logger.info("Listener suppression receipt rejected a changed held source/event")
                    return false
                }
            }
            for value in held {
                guard let row = rowsByID[value.id] else { continue }
                if value.episode.pendingDiscoveryOwnerKey != row.ownerKey { value.episode.pendingDiscoveryOwnerKey = row.ownerKey }
                if value.episode.pendingDiscoveryData != row.data { value.episode.pendingDiscoveryData = row.data }
            }
            return true
        } catch {
            logger.info("Listener discovery suppression lost its binding lifetime")
            return false
        }
    }

    /// Resolve a proposed binding through the same rules used by an installed client.
    func discoveryOwnerForBinding(profile: ServerProfile?, activeProfileID: String?,
                                  client: (any SyncClient)?) -> String? {
        resolvedDiscoveryOwner(client: client, binding: (profile, activeProfileID,
            EpisodeDiscoveryOwner.key(profile: profile, activeProfileID: activeProfileID)))
    }

    enum DiscoveryPublicationError: Error {
        case retirementFailed
        case savedProfilesChanged
    }

    /// Drain entered discovery commits before exposing a new binding through the existing publisher.
    @discardableResult
    func withDiscoveryBindingPublication(profile: ServerProfile?, activeProfileID: String?,
                                         client: (any SyncClient)?,
                                         retiringOwners: Set<String> = [],
                                         restoringLeaseOnRefusal: Bool = false,
                                         publish: @MainActor () throws -> Void) async throws -> EpisodeDiscoveryLease? {
        let previousLease = captureDiscoveryLease()
        let owner = discoveryOwnerForBinding(profile: profile, activeProfileID: activeProfileID, client: client)
        let prepare: (@MainActor () async throws -> Void)?
        if retiringOwners.isEmpty {
            prepare = nil
        } else {
            prepare = { @MainActor in
                guard await self.syncStore.retirePendingEpisodeWork(owners: retiringOwners) else {
                    if Task.isCancelled { throw CancellationError() }
                    throw DiscoveryPublicationError.retirementFailed
                }
            }
        }
        let lease = try await discoveryCoordinator.publish(to: owner, prepare: prepare,
                                                           restoringLeaseOnRefusal: restoringLeaseOnRefusal,
                                                           publication: publish)
        if let lease, lease != previousLease, !Task.isCancelled, discoveryOwnerKey == lease.ownerKey {
            await downloadManager?.resumeAuthorizedAcceptedRequests(ownerKey: lease.ownerKey)
        }
        return lease
    }

    private func resolvedDiscoveryOwner(
        client: (any SyncClient)?,
        binding: (profile: ServerProfile?, id: String?, key: String)
    ) -> String? {
        guard let client else { return binding.key }
        if let gpodder = client as? GPodderClient {
            if let profile = binding.profile {
                let expectedFlavor: GPodderClient.ServerFlavor = profile.profileType == .gpodderNet ? .gpodderNet : .nextcloud
                guard !profile.isLocal, profile.profileType != .yourpodsPro,
                      profile.baseUrl.map(URLSanitizer.sanitize) == gpodder.baseUrl,
                      profile.username == gpodder.username, expectedFlavor == gpodder.flavor else { return nil }
                return binding.key
            }
            // The factory explicitly supports a wired gPodder client without a saved profile.
            // Its immutable connection fields supply the real binding; passwords/device IDs do not.
            let remote = EpisodeDiscoveryOwner.profilelessGPodderKey(baseURL: gpodder.baseUrl,
                                                                     username: gpodder.username, flavor: gpodder.flavor)
            return binding.id.map { "profile:\($0):\(remote)" } ?? remote
        }
        guard let profile = binding.profile, !profile.isLocal else { return nil }
        if let pro = client as? YourPodsProClient {
            guard profile.profileType == .yourpodsPro,
                  profile.baseUrl.map(URLSanitizer.sanitize) == pro.baseUrl else { return nil }
        }
        // Other SyncClient implementations need an explicit saved binding; never infer Vault
        // from the absence of account metadata for a remote client.
        return binding.key
    }

    private func rejectUnresolvedDiscoveryBinding() {
        discoveryBindingUnavailable = true
        // All of this runs synchronously on main. Only the currently owned pipeline is cancelled;
        // direct refresh callers keep their task, and a later run has a different failure identity.
        if let syncRunID {
            discoveryBindingFailureRunID = syncRunID
            syncTask?.cancel()
        }
        logger.warning("Feed discovery binding unresolved or changed before rewiring — deferring this refresh")
    }

    func refreshAllFeeds() async -> [Episode] {
        isRefreshing = true
        defer { isRefreshing = false }

        // Cancellation gate: a cancelled refresh must not fetch, apply, or
        // save — the orchestrator gates run BETWEEN steps; this protects the
        // step body when cancellation lands during the preceding await.
        guard !Task.isCancelled else {
            logger.info("refreshAllFeeds cancelled — skipping fetch and save")
            return []
        }

        guard let lease = EpisodeDiscoveryRunScope.lease ?? captureDiscoveryLease() else {
            rejectUnresolvedDiscoveryBinding()
            return []
        }
        guard discoveryCoordinator.isCurrent(lease), discoveryOwnerKey == lease.ownerKey else { return [] }
        discoveryBindingUnavailable = false
        let feedsToRefresh = subscriptions
        guard !feedsToRefresh.isEmpty else { return [] }

        // Capture only Sendable values (URL strings, auth headers) before entering the
        // TaskGroup. No SwiftData object crosses the actor boundary.
        let fetchInputs: [(url: String, authHeader: String?)] = feedsToRefresh.map { podcast in
            let auth = podcast.requiresAuth
                ? KeychainHelper.shared.buildBasicAuthHeader(forPodcastUrl: podcast.url)
                : nil
            return (url: podcast.url, authHeader: auth)
        }

        let feedLogger = self.logger
        let rss = self.rssService
        let store = syncStore

        @MainActor func apply(_ results: [FeedFetchResult]) async -> FeedApplyOutcome? {
            guard !Task.isCancelled, discoveryCoordinator.isCurrent(lease),
                  discoveryOwnerKey == lease.ownerKey else { return nil }
            let feeds = results.map { EpisodeDiscoveryTarget(episodeID: nil, feedURL: $0.url, episodeGUID: "", audioURL: nil) }
            return try? await discoveryCoordinator.withCommit(lease, resources: feeds) {
                let outcome = await store.applyFeedResults(results, discoveryOwner: lease.ownerKey)
                // A committed rename must be recorded under the old visible binding
                // before publication finishes joining this commit, even on expiry.
                if outcome.persisted, self.discoveryOwnerKey == lease.ownerKey {
                    for migration in outcome.urlMigrations {
                        self.migrateSubscriptionURL(from: migration.oldUrl, to: migration.newUrl)
                        self.addPendingSubscriptionAdd(migration.newUrl)
                        self.addPendingSubscriptionRemoval(migration.oldUrl)
                        feedLogger.info("Feed URL migration queued for the next subscription sync")
                    }
                }
                return outcome
            }
        }

        @Sendable func fetch(_ input: (url: String, authHeader: String?)) async -> FeedFetchResult? {
            do {
                guard let (parsed, episodes) = try await rss.fetchFeed(
                    url: input.url, authHeader: input.authHeader
                ) else {
                    // 304 Not Modified — feed unchanged, skip
                    return nil
                }
                return FeedFetchResult(
                    url: input.url,
                    authHeader: input.authHeader,
                    parsed: parsed,
                    episodes: episodes
                )
            } catch {
                // Log the error — don't lose the rest of the refresh for one feed
                feedLogger.error("Failed to fetch \(input.url): \(error.localizedDescription)")
                return nil
            }
        }

        // ── Fetch and apply, interleaved ────────────────────────────────────────
        //
        // A **sliding window**, not a strided batch barrier. The previous shape drained
        // each group of `maxConcurrentFetches` completely before starting the next, so
        // every group cost its slowest member — nine feeds answering in 300ms bought
        // nothing while the tenth held the barrier, and on a 200-subscription library
        // that is twenty serial rounds. Here a completing fetch immediately refills its
        // own slot, so the run costs the sum of the work rather than the sum of the
        // worst cases.
        var pending: [FeedFetchResult] = []
        var newEpisodeGuids: [String] = []
        var urlMigrations: [FeedURLMigration] = []
        var appliedFeedCount = 0
        var attemptedCount = 0
        var nextInput = 0
        /// Feeds fetched and parsed but never committed — their validators have to go.
        var unpersistedUrls: [String] = []

        await withTaskGroup(of: FeedFetchResult?.self) { group in
            while nextInput < fetchInputs.count, nextInput < Self.maxConcurrentFetches {
                let input = fetchInputs[nextInput]
                nextInput += 1
                group.addTask { await fetch(input) }
            }

            while let result = await group.next() {
                attemptedCount += 1
                if let result { pending.append(result) }
                guard discoveryCoordinator.isCurrent(lease), discoveryOwnerKey == lease.ownerKey else {
                    group.cancelAll()
                    continue
                }

                // Refill the slot this result just freed. Cancellation stops the refill
                // rather than the drain: the children already in flight still have to be
                // awaited, and what they return is still worth committing.
                if nextInput < fetchInputs.count, !Task.isCancelled {
                    let input = fetchInputs[nextInput]
                    nextInput += 1
                    group.addTask { await fetch(input) }
                }

                guard pending.count >= Self.feedApplyBatchSize, !Task.isCancelled else { continue }
                let batch = pending
                pending = []
                guard let outcome = await apply(batch), outcome.persisted else {
                    unpersistedUrls.append(contentsOf: batch.map(\.url))
                    continue
                }
                appliedFeedCount += batch.count
                newEpisodeGuids.append(contentsOf: outcome.newEpisodeGuids)
                urlMigrations.append(contentsOf: outcome.urlMigrations)
            }
        }

        // Cancellation gate. This stays exactly as strict as it was — a write
        // straddling suspension is killed with 0xDEAD10CC — but it no longer costs the
        // whole run, because everything committed above is already durable.
        if Task.isCancelled || !discoveryCoordinator.isCurrent(lease) || discoveryOwnerKey != lease.ownerKey {
            logger.info("refreshAllFeeds cancelled after fetch — \(appliedFeedCount) feed(s) already applied, discarding \(pending.count) unapplied result(s), skipping final save")
            unpersistedUrls.append(contentsOf: pending.map(\.url))
        } else if !pending.isEmpty {
            if let outcome = await apply(pending), outcome.persisted {
                appliedFeedCount += pending.count
                newEpisodeGuids.append(contentsOf: outcome.newEpisodeGuids)
                urlMigrations.append(contentsOf: outcome.urlMigrations)
            } else {
                unpersistedUrls.append(contentsOf: pending.map(\.url))
            }
            pending = []
        }

        // Every feed above that was fetched and parsed but never reached the store has
        // an ETag recorded for it. Left alone it answers 304 on the next refresh,
        // `fetchFeed` returns nil, this code reads that as "unchanged", and those
        // episodes are gone for good — the discard bug again, one layer down. Dropping
        // the validators makes the retry unconditional. UserDefaults only, so it is safe
        // on the cancelled path too.
        if !unpersistedUrls.isEmpty {
            await rssService.invalidateValidators(for: unpersistedUrls)
            logger.info("Dropped conditional validators for \(unpersistedUrls.count) feed(s) whose content was not committed — they will be re-fetched in full")
        }

        // Diagnostic tally: distinguishes "all feeds unchanged/304" and "all fetches
        // failed" from "fetched fine but nothing new" when investigating stale feeds.
        logger.info("Feed fetch tally: \(feedsToRefresh.count) subscription(s), \(attemptedCount) attempted → \(appliedFeedCount) applied, \(pending.count) discarded unapplied, \(attemptedCount - appliedFeedCount - pending.count) unchanged/304 or failed")

        // Same for a feed that renamed itself: the old URL's validator now vouches for
        // episodes filed under the new one, and nothing will fetch the old URL again.
        if !urlMigrations.isEmpty {
            await rssService.invalidateValidators(for: urlMigrations.map(\.oldUrl))
        }

        // Do not publish old refresh state through the current profile.
        guard discoveryCoordinator.isCurrent(lease), discoveryOwnerKey == lease.ownerKey else { return [] }
        reconcileAfterBackgroundWrites()

        // A cancelled refresh must not feed auto-queue/auto-download — but what it
        // managed to fetch is in the store, and the next cycle carries on from there.
        guard !Task.isCancelled else { return [] }

        // Refetch new episodes from main context (SyncStore inserted on background)
        let newEpisodes = episodes(withGuids: newEpisodeGuids)

        // Watch plays of episodes the iPhone had not seen. Before the caller's
        // processNewEpisodes, so an episode finished on the Watch is not auto-queued.
        applyPendingWatchActions()
        
        logger.info("Refreshed all feeds: \(newEpisodes.count) new episodes found")
        return newEpisodes
    }

    /// Fetch episodes from the main context by GUIDs.
    /// Used after SyncStore background writes to get main-context references.
    ///
    /// Uses a FetchDescriptor instead of traversing `Podcast.episodes`
    /// relationships — the relationship cache can be stale after cross-context
    /// writes (SyncStore inserts on a background actor), causing newly inserted
    /// episodes to be invisible even after `refreshAllFromStore()`.
    ///
    /// **Batched, NOT indexed.** Several call sites used to describe this as an
    /// "indexed fetch"; it is not. `Episode.guid` carries no `#Index`, so this is a
    /// full table scan — one scan for the whole guid list. That is the win: it
    /// replaces O(podcasts × episodes) relationship faulting and, crucially, it does
    /// not scale with the number of guids requested. Do not reason about it as if the
    /// predicate were index-backed. (Adding `#Index` would not help a shipping store:
    /// SwiftData never applies a newly-declared index to an existing store, verified
    /// against a 50k-row store — `sqlite_master` showed no index after the rebuild
    /// while a fresh store planned `SEARCH … USING COVERING INDEX`.)
    func episodes(withGuids guids: [String]) -> [Episode] {
        guard !guids.isEmpty else { return [] }
        let guidSet = Set(guids)
        do {
            let descriptor = FetchDescriptor<Episode>(
                predicate: #Predicate { guidSet.contains($0.guid) }
            )
            return try modelContext.fetch(descriptor)
        } catch {
            // A throw here (e.g. SwiftData failing to translate the Set-membership
            // predicate on some OS versions) must NOT silently return [] — that would
            // drop every new episode and resurface "feeds not updating" with no trace.
            // Log it and fall back to an in-memory filter, which cannot throw.
            logger.error("episodes(withGuids:) predicate fetch failed: \(error.localizedDescription) — falling back to in-memory filter")
            let all = (try? modelContext.fetch(FetchDescriptor<Episode>())) ?? []
            return all.filter { guidSet.contains($0.guid) }
        }
    }

    /// Resolve the download-cleanup policy that applies to each of a specific
    /// set of episode guids beyond the global default — typically
    /// `DownloadManager.playedDates.keys`, the only guids `cleanupExpiredDownloads`
    /// will ever consult (it falls back to the global policy for a guid missing here).
    /// A subscribed show's per-podcast override wins; a download whose show is no
    /// longer subscribed gets the policy captured when it left.
    ///
    /// The previous call site built this dictionary by walking
    /// EVERY episode of every override podcast on EVERY foreground, even
    /// though only a handful of guids are ever looked up. Two things keep
    /// this fast without changing behavior:
    ///
    /// 1. Fast path — when no subscription carries an override (the
    ///    overwhelmingly common case), bail before touching a single
    ///    episode: cost is O(subscriptions), same order as before.
    /// 2. Slow path — one batched `episodes(withGuids:)` fetch for just the
    ///    requested guids, instead of an O(episodes) walk per override
    ///    podcast. (`Episode.guid` is not `@Attribute`-indexed, so this is
    ///    still a full-table scan under the hood — but exactly ONE scan,
    ///    not one per override podcast and not one per guid.)
    ///
    /// **This trades a bounded cost for an unbounded one, and is not a free
    /// win in every configuration.** The slow path's cost scales with the
    /// TOTAL episode count in the store (it is a scan), whereas the old walk
    /// scaled with the override podcasts' own episode footprint. Measured on
    /// a 60,000-episode store (medians of interleaved, warmed trials):
    ///
    /// | configuration                      | old      | new     |
    /// |------------------------------------|----------|---------|
    /// | no overrides (fast path)           | 0.268ms  | 0.270ms |
    /// | ONE override podcast of 300        | 0.357ms  | 3.832ms |
    /// | 5 override podcasts x 5,000 eps    | 25.21ms  | 5.80ms  |
    /// | ...same, cold relationship cache   | 1959.6ms | 8.86ms  |
    ///
    /// So a user who overrides a single show pays ~3.5ms more per foreground
    /// than before. That was accepted deliberately: this runs on
    /// `scenePhase == .active`, where the relationship cache is typically
    /// COLD, and the old code's cost there is unbounded in the override
    /// footprint — the measured cold worst case is ~2 SECONDS of main-thread
    /// work. The new path is bounded at single-digit milliseconds in every
    /// configuration measured. If `Episode.guid` ever gains an index, the
    /// scan disappears and the sparse case stops regressing.
    ///
    /// `episodes(withGuids:)` is store-wide, not profile-scoped, so matches
    /// are grouped back to podcasts in `subscriptions` (the active profile)
    /// — matching what the old subscription-walk would have seen.
    ///
    /// Tie-break parity: `Episode.guid` has no uniqueness constraint, and
    /// RSS `<guid>` is only unique *within* a single feed — the same guid
    /// can legitimately exist under two different `Podcast` rows (most
    /// plausibly two Podcast rows for the same show mid-URL-migration). The
    /// old algorithm was last-writer-wins over `subscriptions` order
    /// (`podcastPolicies[episode.guid] = policy`, walked in that order).
    /// This iterates `subscriptions` in the same order and overwrites in
    /// the same way, so a collision resolves identically — see
    /// `test_resolvesLastPodcastInSubscriptionsOrder_whenSameGuidExistsUnderTwoOverridePodcasts`.
    func downloadCleanupPolicyOverrides(forGuids guids: [String]) -> [String: DownloadCleanupPolicy] {
        guard !guids.isEmpty else { return [:] }

        var result: [String: DownloadCleanupPolicy] = [:]

        let overridePodcasts = subscriptions.filter { $0.effectiveSettings.downloadCleanupPolicy != nil }
        if !overridePodcasts.isEmpty {
            let matchingEpisodes = episodes(withGuids: guids)
            if !matchingEpisodes.isEmpty {
                let episodesByPodcastUrl = Dictionary(grouping: matchingEpisodes, by: { $0.podcastUrl ?? "" })
                for podcast in overridePodcasts {
                    guard let policy = podcast.effectiveSettings.downloadCleanupPolicy,
                          let matches = episodesByPodcastUrl[podcast.url] else { continue }
                    for episode in matches {
                        result[episode.guid] = policy
                    }
                }
            }
        }

        // A download whose show was unsubscribed keeps the policy captured then.
        for guid in guids where result[guid] == nil {
            if let captured = downloadManager?.record(for: guid)?.capturedCleanupPolicy { result[guid] = captured }
        }
        return result
    }

    /// What the storage limit needs about each download, from one store fetch.
    ///
    /// A GUID can name more than one row (two `Podcast` rows for one show, mid-migration): the download counts as
    /// played only if every row is, and as unplayed if any row is, so a split verdict never makes it evictable.
    func downloadStorageFacts(forGuids guids: [String]) -> [String: DownloadStorageFact] {
        let rowsByGuid = Dictionary(grouping: episodes(withGuids: guids), by: \.guid)
        var facts: [String: DownloadStorageFact] = [:]
        for guid in guids {
            let rows = rowsByGuid[guid] ?? []
            let podcastUrl = rows.compactMap(\.podcastUrl).first ?? downloadManager?.record(for: guid)?.podcastUrl ?? ""
            facts[guid] = DownloadStorageFact(policy: downloadCleanupPolicy(forGuid: guid, podcastUrl: podcastUrl),
                                              libraryPlayed: !rows.isEmpty && rows.allSatisfy(\.isPlayed),
                                              libraryUnplayed: rows.contains { !$0.isPlayed })
        }
        return facts
    }

    // MARK: - Sync Building Blocks (called by SyncOrchestrators)

    /// One pass at the end of the owned refresh. Keep only a page and at most one recovered
    /// envelope in memory; the compact cursor can recover membership across changed page boundaries.
    func drainPendingNotificationWork(lease: EpisodeDiscoveryLease, settingsManager: SettingsManager) async {
        guard activeNotificationDrainToken == nil else { return }
        let token = UUID()
        activeNotificationDrainToken = token
        defer { activeNotificationDrainToken = nil }

        let service = episodeNotificationService
        let store = syncStore
        let ownsDrain: @MainActor @Sendable () -> Bool = {
            !Task.isCancelled && self.activeNotificationDrainToken == token
                && self.discoveryCoordinator.isCurrent(lease) && self.discoveryOwnerKey == lease.ownerKey
        }

        guard ownsDrain(), var cursor = await store.capturePendingEpisodeWorkCursor(
            owner: lease.ownerKey, indexNotificationEvents: true), ownsDrain() else { return }
        var attempted = Set<UUID>()

        func targets(_ rows: [PendingEpisodeWorkSnapshot]) -> [EpisodeDiscoveryTarget] {
            rows.map { EpisodeDiscoveryTarget(episodeID: $0.episodeID, feedURL: $0.feedURL,
                episodeGUID: $0.episodeGUID, audioURL: $0.sourceAudioURL) }
        }
        func settle(_ rows: [PendingEpisodeWorkSnapshot], as disposition: PendingEpisodeWork.Disposition) async {
            guard ownsDrain(), !rows.isEmpty else { return }
            let acknowledgements = rows.map { row in
                EpisodeWorkAcknowledgement(episodeID: row.episodeID, eventID: row.eventID, ownerKey: row.ownerKey,
                    feedURL: row.feedURL, episodeGUID: row.episodeGUID, audioURL: row.sourceAudioURL,
                    notification: disposition, notificationEnvelopeID: row.work.notificationEnvelope?.requestID)
            }
            _ = try? await self.discoveryCoordinator.withCommit(lease, resources: targets(rows)) {
                await store.acknowledgeEpisodeWork(acknowledgements)
            }
        }
        let policyAllows: @MainActor @Sendable (PendingEpisodeWorkSnapshot, ApplicationState, Date) -> Bool = { row, state, now in
            guard settingsManager.newEpisodeNotificationsEnabled, row.notificationsEnabled == true,
                  row.work.notificationSuppressedByListener != true,
                  !row.isPlayed, !self.episodeActionSync.isHidden(guid: row.episodeGUID),
                  (!row.isInteracted || row.work.automaticQueueIntent == row.eventID),
                  self.subscriptions.contains(where: {
                      $0.url == row.feedURL && $0.effectiveSettings.notificationsEnabled == true
                  }) else { return false }
            guard state == .active else { return true }
            return row.publishedAt.map {
                now.timeIntervalSince($0) > NewEpisodeNotificationService.foregroundStaleThreshold
            } == true
        }
        func assignment(_ rows: [PendingEpisodeWorkSnapshot]) -> NotificationEnvelopeAssignment? {
            guard let first = rows.first else { return nil }
            let body = rows.count == 1 ? first.episodeTitle : NewEpisodeNotificationCopy.count(rows.count)
            let envelope = FrozenEpisodeNotification(requestID: UUID(), memberEventIDs: rows.map(\.eventID),
                podcastURL: first.feedURL, title: first.podcastTitle, body: body,
                categoryIdentifier: NewEpisodeNotificationService.categoryIdentifier)
            return NotificationEnvelopeAssignment(envelope: envelope, members: rows)
        }
        func send(_ envelope: FrozenEpisodeNotification, rows: [PendingEpisodeWorkSnapshot]) async {
            guard ownsDrain(), !rows.isEmpty else { return }
            _ = try? await self.discoveryCoordinator.withCommit(lease, resources: targets(rows)) {
                guard ownsDrain() else { throw CancellationError() }
                let result = await service.deliver(envelope, isCurrent: { ownsDrain() }, mayAdd: { @MainActor in
                    let state = await service.applicationStateProvider()
                    guard ownsDrain(),
                          await store.validateNotificationEnvelope(envelope, members: rows), ownsDrain() else { return false }
                    let now = Date()
                    return rows.allSatisfy { policyAllows($0, state, now) }
                })
                guard ownsDrain(),
                      !result.acceptedEventIDs.isEmpty || !result.suppressedEventIDs.isEmpty else { return false }
                // Newly frozen rows were saved after these snapshots were read; use the stored
                // request ID and retire only the exact member IDs the service returned.
                let acknowledgements = rows.compactMap { row -> EpisodeWorkAcknowledgement? in
                    let disposition: PendingEpisodeWork.Disposition
                    if result.acceptedEventIDs.contains(row.eventID) { disposition = .accepted }
                    else if result.suppressedEventIDs.contains(row.eventID) { disposition = .suppressed }
                    else { return nil }
                    return EpisodeWorkAcknowledgement(episodeID: row.episodeID, eventID: row.eventID, ownerKey: row.ownerKey,
                        feedURL: row.feedURL, episodeGUID: row.episodeGUID, audioURL: row.sourceAudioURL,
                        notification: disposition, notificationEnvelopeID: envelope.requestID)
                }
                return await store.acknowledgeEpisodeWork(acknowledgements)
            }
        }

        while !cursor.isExhausted {
            guard ownsDrain() else { return }
            let ids = cursor.nextPage(limit: 100)
            guard let page = await store.pendingEpisodeWork(owner: lease.ownerKey, episodeIDs: ids),
                  ownsDrain() else { return }
            let pending = page.filter { $0.work.notification == .pending }

            for row in pending {
                guard let old = row.work.notificationEnvelope,
                      attempted.insert(old.requestID).inserted else { continue }
                let memberIDs = cursor.episodeIDs(forNotificationEvents: old.memberEventIDs)
                guard let loaded = await store.pendingEpisodeWork(owner: lease.ownerKey, episodeIDs: memberIDs),
                      ownsDrain() else { return }
                let byEvent = Dictionary(loaded.lazy.filter { $0.work.notificationEnvelope == old
                    && $0.work.notification == .pending }.map { ($0.eventID, $0) }, uniquingKeysWith: { first, _ in first })
                let members = old.memberEventIDs.compactMap { byEvent[$0] }
                guard !members.isEmpty else { continue }

                // An existing request may already have alerted the listener. Check positive evidence
                // before deciding whether to suppress or replace under current settings or feed URL.
                let accepted = await service.hasSystemEvidence(for: old)
                guard ownsDrain() else { return }
                if accepted {
                    await settle(members, as: .accepted)
                    continue
                }
                let state = await service.applicationStateProvider()
                guard ownsDrain() else { return }
                let now = Date()
                let eligible = members.filter { policyAllows($0, state, now) }
                let ineligible = members.filter { !policyAllows($0, state, now) }
                if eligible.count == old.memberEventIDs.count,
                   eligible.allSatisfy({ $0.feedURL == old.podcastURL }) {
                    await send(old, rows: eligible)
                    continue
                }

                // Missing or newly ineligible members (or an RSS redirect) change the request.
                // Never reuse the old request UUID with new content or membership.
                let eligibleFeeds = Dictionary(grouping: eligible, by: \.feedURL)
                let replacements = eligibleFeeds.keys.sorted().compactMap { assignment(eligibleFeeds[$0] ?? []) }
                let saved = try? await self.discoveryCoordinator.withCommit(lease, resources: targets(members)) {
                    guard ownsDrain() else { throw CancellationError() }
                    return await store.replaceNotificationEnvelopes(old: old, replacements: replacements,
                        suppressed: ineligible)
                }
                guard ownsDrain() else { return }
                if saved == true {
                    for fresh in replacements {
                        attempted.insert(fresh.envelope.requestID)
                        await send(fresh.envelope, rows: fresh.members)
                        guard ownsDrain() else { return }
                    }
                }
            }

            let unassigned = pending.filter { $0.work.notificationEnvelope == nil }
            guard !unassigned.isEmpty else { continue }
            // Avoid calling the platform merely to suppress a page when alerts are disabled.
            let state: ApplicationState = settingsManager.newEpisodeNotificationsEnabled
                ? await service.applicationStateProvider() : .background
            guard ownsDrain() else { return }
            let now = Date()
            await settle(unassigned.filter { !policyAllows($0, state, now) }, as: .suppressed)
            guard ownsDrain() else { return }
            let byFeed = Dictionary(grouping: unassigned.filter { policyAllows($0, state, now) }, by: \.feedURL)
            for feed in byFeed.keys.sorted() {
                guard let fresh = assignment(byFeed[feed] ?? []) else { continue }
                let saved = try? await self.discoveryCoordinator.withCommit(lease, resources: targets(fresh.members)) {
                    guard ownsDrain() else { throw CancellationError() }
                    return await store.prepareNotificationEnvelope(fresh)
                }
                if saved == true {
                    attempted.insert(fresh.envelope.requestID)
                    await send(fresh.envelope, rows: fresh.members)
                }
                guard ownsDrain() else { return }
            }
        }
    }


    /// Replay one exact raw-ID page at a time. The cursor retains only IDs and ordering facts; decoded work,
    /// QueueItems and acknowledgements never outlive their <=100-row page.
    private func drainPendingEpisodeActions(playerManager: PlayerManager, downloadManager: DownloadManager,
                                            settingsManager: SettingsManager,
                                            lease: EpisodeDiscoveryLease) async -> Set<PersistentIdentifier>? {
        guard discoveryCoordinator.isCurrent(lease), discoveryOwnerKey == lease.ownerKey else { return nil }
        let store = syncStore
        guard let cursor = await store.capturePendingEpisodeWorkCursor(owner: lease.ownerKey),
              discoveryCoordinator.isCurrent(lease), discoveryOwnerKey == lease.ownerKey else { return nil }
        let controlledIDs = Set(cursor.episodeIDs)

        func loadPage(feedURL: String, pageNumber: Int) async -> [PendingEpisodeWorkSnapshot]? {
            guard !Task.isCancelled, discoveryCoordinator.isCurrent(lease), discoveryOwnerKey == lease.ownerKey else { return nil }
            let ids = cursor.pageIDs(feedURL: feedURL, page: pageNumber, limit: 100)
            guard !ids.isEmpty,
                  let page = await store.pendingEpisodeWork(owner: lease.ownerKey, episodeIDs: ids),
                  !Task.isCancelled, discoveryCoordinator.isCurrent(lease), discoveryOwnerKey == lease.ownerKey else { return nil }
            // A row rebound to another feed after cursor capture is consumed in this pass but deferred;
            // the next cycle captures it under its current feed/order facts.
            return page.filter { $0.feedURL == feedURL }
        }
        func savePageAcks(_ values: [PersistentIdentifier: EpisodeWorkAcknowledgement]) async -> Bool {
            guard !values.isEmpty else { return true }
            guard discoveryCoordinator.isCurrent(lease), discoveryOwnerKey == lease.ownerKey else { return false }
            let page = Array(values.values)
            let resources = page.map { EpisodeDiscoveryTarget(episodeID: $0.episodeID, feedURL: $0.feedURL,
                episodeGUID: $0.episodeGUID, audioURL: $0.audioURL) }
            _ = try? await discoveryCoordinator.withCommit(lease, resources: resources) {
                await store.acknowledgeEpisodeWork(page)
            }
            // An acknowledgement failure leaves this page retryable. It must not block an
            // independent download or a later page while this run still owns the binding.
            return !Task.isCancelled && discoveryCoordinator.isCurrent(lease) && discoveryOwnerKey == lease.ownerKey
        }
        func addAck(_ snapshot: PendingEpisodeWorkSnapshot,
                    queue: PendingEpisodeWork.Disposition? = nil,
                    download: PendingEpisodeWork.Disposition? = nil,
                    into acknowledgements: inout [PersistentIdentifier: EpisodeWorkAcknowledgement]) {
            var value = acknowledgements[snapshot.episodeID] ?? EpisodeWorkAcknowledgement(
                episodeID: snapshot.episodeID, eventID: snapshot.eventID, ownerKey: snapshot.ownerKey,
                feedURL: snapshot.feedURL, episodeGUID: snapshot.episodeGUID, audioURL: snapshot.sourceAudioURL,
                queue: nil, download: nil, notification: nil)
            if queue != nil { value.queue = queue }
            if download != nil { value.download = download }
            acknowledgements[snapshot.episodeID] = value
        }
        func listenerEligible(_ snapshot: PendingEpisodeWorkSnapshot, podcast: Podcast) -> Bool {
            if let cutoff = podcast.effectiveSettings.markedPlayedBefore,
               let published = snapshot.queueItem?.pubDate, published <= cutoff { return false }
            return !snapshot.isPlayed && !snapshot.isStale && snapshot.queueItem != nil
                && !episodeActionSync.isHidden(guid: snapshot.episodeGUID)
                && (!snapshot.isInteracted || snapshot.work.automaticQueueIntent == snapshot.eventID)
        }

        for feedURL in cursor.feedURLs {
            let pageCount = cursor.pageCount(feedURL: feedURL, limit: 100)
            guard pageCount > 0 else { continue }
            guard let podcast = subscriptions.first(where: { $0.url == feedURL }) else {
                // An unsubscribed feed is terminal for queue/download, handled one bounded page at a time.
                for pageNumber in 0..<pageCount {
                    guard let page = await loadPage(feedURL: feedURL, pageNumber: pageNumber) else { return nil }
                    var acknowledgements: [PersistentIdentifier: EpisodeWorkAcknowledgement] = [:]
                    for snapshot in page {
                        if snapshot.work.queue == .pending { addAck(snapshot, queue: .suppressed, into: &acknowledgements) }
                        if snapshot.work.download == .pending { addAck(snapshot, download: .suppressed, into: &acknowledgements) }
                    }
                    guard await savePageAcks(acknowledgements) else { return nil }
                }
                continue
            }

            // insertNext prepends each page, so priority mode visits older pages first. Row order within
            // every page remains pubDate/season/episode/feed-index/GUID order from the frozen index.
            let queueMode = podcast.effectiveSettings.autoQueueMode ?? settingsManager.defaultAutoQueueMode
            let queuePageOrder = queueMode == .priority ? Array((0..<pageCount).reversed()) : Array(0..<pageCount)
            for pageNumber in queuePageOrder {
                guard let page = await loadPage(feedURL: feedURL, pageNumber: pageNumber) else { return nil }
                var acknowledgements: [PersistentIdentifier: EpisodeWorkAcknowledgement] = [:]
                var eligible: [PendingEpisodeWorkSnapshot] = []
                for snapshot in page where snapshot.work.queue == .pending {
                    if listenerEligible(snapshot, podcast: podcast), queueMode != .off {
                        eligible.append(snapshot)
                    } else {
                        addAck(snapshot, queue: .suppressed, into: &acknowledgements)
                    }
                }
                let candidates = eligible
                if !candidates.isEmpty {
                    let events = Set(candidates.compactMap { snapshot -> QueueDiscoveryEventReceipt? in
                        guard let item = snapshot.queueItem else { return nil }
                        return QueueDiscoveryEventReceipt(feedURL: snapshot.feedURL,
                            episodeGUID: snapshot.episodeGUID, audioURL: item.audioUrl, eventID: snapshot.eventID)
                    })
                    let resources = candidates.map { EpisodeDiscoveryTarget(episodeID: $0.episodeID,
                        feedURL: $0.feedURL, episodeGUID: $0.episodeGUID, audioURL: $0.queueItem?.audioUrl) }
                    do {
                        guard events.count == candidates.count else { throw QueuePersistenceError.invalidSnapshot }
                        try await playerManager.audioManager.awaitQueueRestoration()
                        let receipt = try await discoveryCoordinator.withCommit(lease, resources: resources) {
                            guard await store.validatePendingEpisodeWork(candidates, action: .queue),
                                  candidates.allSatisfy({ listenerEligible($0, podcast: podcast) }),
                                  await store.prepareAutomaticQueueIntents(candidates),
                                  !Task.isCancelled, candidates.allSatisfy({ listenerEligible($0, podcast: podcast) }),
                                  (podcast.effectiveSettings.autoQueueMode ?? settingsManager.defaultAutoQueueMode) == queueMode else {
                                throw CancellationError()
                            }
                            return try await playerManager.enqueueDiscoveredItems(candidates.compactMap(\.queueItem),
                                events: events, lease: lease, settingsManager: settingsManager,
                                playNext: queueMode == .priority)
                        }
                        guard discoveryCoordinator.isCurrent(lease), discoveryOwnerKey == lease.ownerKey else { return nil }
                        if receipt.includedDiscoveryEvents.isSuperset(of: events) {
                            for snapshot in candidates { addAck(snapshot, queue: .accepted, into: &acknowledgements) }
                        }
                    } catch {
                        // Keep queue disposition pending when intent, source validation or durable receipt fails.
                    }
                }
                guard await savePageAcks(acknowledgements) else { return nil }
            }

            // Downloads run forward and reread exact pages; no full-cycle array of QueueItems or snapshots.
            for pageNumber in 0..<pageCount {
                guard let page = await loadPage(feedURL: feedURL, pageNumber: pageNumber) else { return nil }
                var acknowledgements: [PersistentIdentifier: EpisodeWorkAcknowledgement] = [:]
                for snapshot in page where snapshot.work.download == .pending {
                    guard listenerEligible(snapshot, podcast: podcast) else {
                        addAck(snapshot, download: .suppressed, into: &acknowledgements)
                        continue
                    }
                    guard podcast.effectiveSettings.autoDownloadNewEpisodes ?? settingsManager.defaultAutoDownload else {
                        addAck(snapshot, download: .suppressed, into: &acknowledgements)
                        continue
                    }
                    guard !downloadManager.autoDownloadsPausedForStorage,
                          case .start = autoDownloadRoute(settingsManager: settingsManager),
                          var item = snapshot.queueItem else { continue }
                    item.privacyMode = podcast.effectiveSettings.privacyMode ?? settingsManager.p3Enabled
                    let request = DownloadRequest(queueItem: item, privacyMode: item.privacyMode)
                    let origin = DownloadDiscoveryOrigin(ownerKey: lease.ownerKey, eventID: snapshot.eventID)
                    do {
                        let resource = EpisodeDiscoveryTarget(episodeID: snapshot.episodeID, feedURL: snapshot.feedURL,
                            episodeGUID: snapshot.episodeGUID, audioURL: item.audioUrl)
                        let accepted = try await discoveryCoordinator.withCommit(lease, resources: [resource]) {
                            guard await store.validatePendingEpisodeWork([snapshot], action: .download),
                                  listenerEligible(snapshot, podcast: podcast),
                                  (podcast.effectiveSettings.autoDownloadNewEpisodes ?? settingsManager.defaultAutoDownload),
                                  !downloadManager.autoDownloadsPausedForStorage,
                                  (podcast.effectiveSettings.privacyMode ?? settingsManager.p3Enabled) == item.privacyMode,
                                  case .start(let liveCellularAllowed) = self.autoDownloadRoute(settingsManager: settingsManager) else {
                                throw CancellationError()
                            }
                            return try await downloadManager.acceptDownload(request, cellularAllowed: liveCellularAllowed, origin: origin)
                        }
                        guard discoveryCoordinator.isCurrent(lease), discoveryOwnerKey == lease.ownerKey else { return nil }
                        let matches: Bool
                        switch accepted {
                        case .accepted(let receipt):
                            matches = receipt.payload.origin == origin
                                && receipt.payload.context.guid == snapshot.episodeGUID
                                && receipt.payload.context.podcastURL == snapshot.feedURL
                                && receipt.payload.context.originalAudioURL == item.audioUrl
                        case .alreadyCompleted(let identity):
                            matches = identity.podcastURL == snapshot.feedURL && identity.originalAudioURL == item.audioUrl
                        }
                        if matches { addAck(snapshot, download: .accepted, into: &acknowledgements) }
                    } catch {
                        // Retryable network/storage/owner refusal leaves this download pending.
                    }
                }
                guard await savePageAcks(acknowledgements) else { return nil }
            }
        }
        return controlledIDs
    }

    /// Auto-queue and auto-download new episodes after an RSS refresh.
    ///
    /// Extracted from `refreshAndSync()` so all 3 orchestrators (Vault, gPodder, Pro)
    /// can call this shared logic after `refreshAllFeeds()`.
    func processNewEpisodes(
        _ newEpisodes: [Episode],
        playerManager: PlayerManager,
        downloadManager: DownloadManager,
        settingsManager: SettingsManager
    ) async {
        guard !discoveryBindingUnavailable, let lease = EpisodeDiscoveryRunScope.lease ?? captureDiscoveryLease() else {
            rejectUnresolvedDiscoveryBinding()
            return
        }
        let owner = lease.ownerKey
        guard !Task.isCancelled, discoveryCoordinator.isCurrent(lease), discoveryOwnerKey == owner else { return }
        // Storage eviction precedes accepting new downloads, including recovered intent.
        downloadManager.enforceStorageLimit()
        let controlledEpisodeIDs = await drainPendingEpisodeActions(playerManager: playerManager,
            downloadManager: downloadManager, settingsManager: settingsManager, lease: lease)
        guard let controlledEpisodeIDs, !Task.isCancelled,
              discoveryCoordinator.isCurrent(lease), discoveryOwnerKey == owner else { return }
        let processableNewEpisodes = newEpisodes.filter { !controlledEpisodeIDs.contains($0.persistentModelID) }
        // Group only unowned/legacy new rows. Pending rows use the receipt-based path above.
        let byPodcast = Dictionary(grouping: processableNewEpisodes, by: { $0.podcastUrl ?? "" })

        for (podcastUrl, episodes) in byPodcast {
            guard let podcast = subscriptions.first(where: { $0.url == podcastUrl }) else { continue }
            let podSettings = podcast.effectiveSettings

            // Filter to only truly "new" unplayed episodes
            let markedBefore = podSettings.markedPlayedBefore
            let sessionInteracted = interactedKeys[podcastUrl] ?? []
            let newOnly = episodes.filter { ep in
                guard !ep.isPlayed else { return false }
                // Skip if shelved — the same guard `freshUnplayedCandidates`
                // carries, for the same reason. Hiding used to write
                // `isPlayed = true`, so the check above caught these for free;
                // now that shelving no longer forges a play, an episode the
                // user (or another device) has hidden would be eligible for
                // auto-queue and auto-download the moment a refresh sees it.
                guard !episodeActionSync.isHidden(guid: ep.guid) else { return false }
                guard !ep.isInteracted else { return false }
                guard !sessionInteracted.contains(ep.guid) else { return false }
                if let markedBefore, let pubDate = ep.pubDate, pubDate <= markedBefore {
                    return false
                }
                return ep.audioUrl != nil
            }

            // Auto-queue new episodes from RSS
            let queueMode = podSettings.autoQueueMode ?? settingsManager.defaultAutoQueueMode
            if queueMode != .off {
                let sorted = newOnly.sorted(by: episodesByFeedOrder)
                playerManager.addToQueue(sorted, playNext: queueMode == .priority)
            }

            // Auto-download (gated by network policy)
            let shouldDownload = podSettings.autoDownloadNewEpisodes ?? settingsManager.defaultAutoDownload
            if shouldDownload, case .start(let cellularAllowed) = autoDownloadRoute(settingsManager: settingsManager) {
                if downloadManager.autoDownloadsPausedForStorage {
                    logger.info("Autodownload skipped: storage limit reached")
                } else {
                    for episode in newOnly {
                        if !downloadManager.isDownloaded(episode.guid),
                           let request = DownloadRequest.make(episode: episode, p3Default: settingsManager.p3Enabled) {
                            downloadManager.download(request, cellularAllowed: cellularAllowed)
                        }
                    }
                }
            }
        }

        // Back-fill auto-downloads for existing unplayed episodes (covers enabling
        // auto-download on an already-subscribed podcast — the new-episode loop
        // above only catches episodes this refresh just discovered).
        //
        // MUST run before autoQueueExistingEpisodes: auto-queue marks the episode
        // it queues as interacted, and the download candidate filter excludes
        // interacted episodes — so queuing first would hide the newest (most
        // wanted) episode from the download back-fill.
        autoDownloadExistingEpisodes(downloadManager: downloadManager, settingsManager: settingsManager)

        // Auto-queue existing unplayed episodes for all subscriptions
        autoQueueExistingEpisodes(playerManager: playerManager, settingsManager: settingsManager)

        // Only unowned/legacy rows use this path. Durable alerts are delivered at the
        // end of the owning sync run so no profile data work waits for Notification Center.
        logger.info("Notification pipeline: \(processableNewEpisodes.count) unowned episode(s), globalToggle=\(settingsManager.newEpisodeNotificationsEnabled)")
        if settingsManager.newEpisodeNotificationsEnabled {
            let episodesToNotify = processableNewEpisodes.filter { episode in
                // Opt-in: only notify for podcasts with explicit notificationsEnabled = true
                let enabled = episode.podcast?.effectiveSettings.notificationsEnabled == true
                if !enabled {
                    logger.debug("Notification pipeline: skipping '\(episode.title)' — podcast '\(episode.podcast?.title ?? "nil")' notificationsEnabled=\(String(describing: episode.podcast?.effectiveSettings.notificationsEnabled))")
                }
                return enabled
            }
            logger.info("Notification pipeline: \(episodesToNotify.count)/\(processableNewEpisodes.count) episode(s) passed per-podcast opt-in filter")
            if !episodesToNotify.isEmpty {
                await episodeNotificationService.postNewEpisodeNotifications(episodesToNotify)
            }
        } else {
            logger.info("Notification pipeline: skipped — global toggle is OFF")
        }
        
        // Update app icon badge count — independent from notifications.
        // Users can enable badges, notifications, or both.
        if let badgeService {
            await badgeService.updateBadgeCount()
        }
    }

    /// Sync subscriptions with auto-retry on empty library.
    ///
    /// Extracted from `refreshAndSync()` so gPodder and Pro orchestrators
    /// can call this without duplicating the retry/recovery logic.
    ///
    /// - Returns: `true` if a fatal auth error occurred: the caller skips its server steps, but the library's own
    ///   feed refresh and auto-queue/download still run (they need no account).
    func syncSubscriptionsWithRecovery() async -> Bool {
        do {
            _ = try await syncSubscriptions()
            lastSyncError = nil
            return false
        } catch let proError as YourPodsProError where proError == .accountLocked {
            logger.info("⟦unlock⟧ server: account pending, pausing sync for this account")
            lastSyncError = proError.errorDescription
            isRefreshing = false
            serverHalfFailedThisCycle = true
            syncAdmission?.serverReportedAccountLocked()
            return true   // fatal — the caller skips its server steps (feeds still refresh)
        } catch let proError as YourPodsProError
            where proError == .forbidden || proError == .unauthorized {
            logger.error("Sync blocked (\(proError.errorDescription ?? "")): skipping the server steps")
            lastSyncError = proError.errorDescription
            isRefreshing = false
            serverHalfFailedThisCycle = true
            return true   // fatal — the caller skips its server steps (feeds still refresh)
        } catch {
            // ── Cancellation guard ──────────────────────────────────────────
            // When the app transitions to background, foregroundSyncTask?.cancel()
            // cancels in-flight URLSession calls, producing URLError(.cancelled).
            // This is an expected lifecycle event, NOT a connectivity failure.
            // Suppress it from the user-facing banner.
            if Task.isCancelled || error.isCancellationError {
                logger.info("Subscription sync cancelled — suppressing error banner")
                return false
            }
            
            logger.error("Subscription sync failed: \(error.localizedDescription)")
            lastSyncError = error.localizedDescription

            // Auto-retry once if the library is empty — catches post-recovery transient failures.
            if subscriptions.isEmpty {
                logger.warning("Library is empty after sync failure — retrying once after delay...")
                try? await Task.sleep(for: .seconds(2))

                // The delay is by far the longest thing in this function, so a
                // backgrounding cancellation lands inside it more often than anywhere
                // else — and `try?` swallows the CancellationError the sleep throws, so
                // without this the retry went out anyway. Cancellation means stop, not
                // try again: the genuine error from the first attempt is already in
                // `lastSyncError` and stands.
                guard !Task.isCancelled else {
                    logger.info("Empty-library retry skipped — sync was cancelled during the retry delay; keeping the original error")
                    return false
                }

                do {
                    _ = try await syncSubscriptions()
                    lastSyncError = nil
                    logger.info("Subscription sync retry succeeded — library restored")
                } catch {
                    // Mirror of the outer suppression above. `cancelActiveSync()` cancels
                    // the tracked inner sync task through its registry, which leaves
                    // `Task.isCancelled` false out here — so the guard above cannot be
                    // the only check. A cancellation is not a connectivity failure and
                    // must not relabel the real one the user is waiting to read.
                    if Task.isCancelled || error.isCancellationError {
                        logger.info("Empty-library retry cancelled — keeping the original error rather than reporting the cancellation")
                        return false
                    }
                    logger.error("Subscription sync retry also failed: \(error.localizedDescription)")
                    lastSyncError = error.localizedDescription
                }
            }
            return false
        }
    }

    /// Refresh feeds, auto-queue new episodes, and auto-download based on per-podcast settings.
    /// This is the "Refresh & Sync" button action.
    ///
    /// Delegates all work to the appropriate `SyncOrchestrator` via `SyncOrchestratorFactory`.
    /// The factory selects the orchestrator based on the active profile type:
    /// - **Vault**: RSS refresh only, no server contact.
    /// - **gPodder**: Subscriptions → RSS → episode actions.
    /// - **Pro**: Settings → subscriptions → RSS → episode actions → stats → groups → queue.
    ///
    /// - Parameter strategy: How to handle conflicts between local and server positions.
    ///   Pass the user's configured `syncConflictStrategy` so the setting is honored.
    /// - Returns: Unresolved conflicts (only populated when strategy is `.ask`).
    @discardableResult
    func refreshAndSync(
        playerManager: PlayerManager,
        downloadManager: DownloadManager,
        settingsManager: SettingsManager,
        strategy: SyncStrategy = .serverWins,
        isBackground: Bool = false
    ) async -> [SyncConflict] {
        await refreshAndSyncReportingOutcome(playerManager: playerManager, downloadManager: downloadManager,
                                             settingsManager: settingsManager, strategy: strategy,
                                             isBackground: isBackground).conflicts
    }

    /// `refreshAndSync`, reporting whether the pipeline it ran or joined finished. Only a
    /// finished one may stamp the foreground-sync debounce.
    func refreshAndSyncReportingOutcome(
        playerManager: PlayerManager,
        downloadManager: DownloadManager,
        settingsManager: SettingsManager,
        strategy: SyncStrategy = .serverWins,
        isBackground: Bool = false
    ) async -> SyncRunOutcome {
        // Single-flight guard: join the in-flight task when coalescing is allowed.
        // withTaskCancellationHandler forwards the CALLER's cancellation into
        // the shared sync task — without it, BGTask expiration and scenePhase
        // cancellation never reach the pipeline (awaiting an unstructured
        // Task's value does not propagate cancellation), and sync keeps
        // opening SQLite write transactions after the background-execution
        // assertion has ended → 0xDEAD10CC. A cancelled shared sync returns
        // partial results; the next sync retries idempotently.
        //
        // Exception (SyncCoalescing): a user-initiated FOREGROUND refresh must NOT
        // adopt an in-flight BACKGROUND sync — the background pipeline defers RSS
        // refresh to last (Priority 5) and is cancellation-prone, so the user's
        // "refresh feeds now" intent would inherit a sync that never reaches RSS.
        //
        // A CANCELLED pipeline is never joined. Leaving the app cancels the sync, and
        // coming straight back asks for another while the cancelled one is still
        // unwinding: joining it returned at once, no sync ran, and the caller stamped the
        // debounce. Wait for it to unwind, then start fresh.
        //
        // Not joinable (foreground displacing background): cancel the in-flight
        // background sync and wait for it to FULLY unwind — its `defer` clears
        // `syncTask`, and every write is suspension-guarded + cancellation-gated,
        // so the cancelled sync cannot leave a straddling SQLite write.
        //
        // Every await sits inside this loop, and the `syncTask` assignment below follows
        // its last check with no await between, so two callers can never both create a
        // task, and a caller that waited re-checks for one another caller started.
        while let existing = syncTask {
            if existing.isCancelled {
                logger.info("refreshAndSync: a cancelled sync is still unwinding — waiting for it before starting a new one")
                _ = await existing.value
                continue
            }
            // A sync started for another profile is never joined, whatever its kind: it holds that profile's client and
            // orchestrator, and would file its account's shows under, and push this profile's pending adds to, the wrong
            // account. Cancel it, wait for it to unwind (a cancelled pipeline writes nothing more), and start this
            // profile's own. The full fix threads the profile id through every step; this closes the join.
            if syncTaskProfileId != activeProfileId {
                logger.info("refreshAndSync: the in-flight sync belongs to another profile — cancelling it and starting this profile's own")
                existing.cancel()
                _ = await existing.value
                continue
            }
            if SyncCoalescing.canJoinInFlight(incomingIsBackground: isBackground, inFlightIsBackground: syncTaskIsBackground) {
                return await withTaskCancellationHandler {
                    await existing.value
                } onCancel: {
                    existing.cancel()
                }
            }
            existing.cancel()
            _ = await existing.value
        }

        let runID = UUID()
        syncRunID = runID
        discoveryBindingUnavailable = false
        let task = Task { @MainActor [weak self] () -> SyncRunOutcome in
            guard let self else { return SyncRunOutcome(conflicts: [], completed: false) }
            
            self.isSyncing = true
            defer {
                self.isSyncing = false
                self.syncTask = nil
                if self.syncRunID == runID { self.syncRunID = nil }
                self.onSyncCompleted?()
            }
            
            // Cooperative cancellation checkpoint — allows BGTask expiration
            // to bail out before starting the heavy sync work.
            guard !Task.isCancelled else { return SyncRunOutcome(conflicts: [], completed: false) }
            guard let runLease = self.captureDiscoveryLease() else {
                self.rejectUnresolvedDiscoveryBinding()
                return SyncRunOutcome(conflicts: [], completed: false)
            }

            // Describe every star from its live Episode BEFORE this sync can delete any —
            // a server-driven unsubscribe cascade-deletes the show's rows mid-sync.
            // One bounded fetch; a UserDefaults write only if changed.
            self.backfillFavoriteSnapshots()
            self.serverHalfFailedThisCycle = false

            let orchestrator = SyncOrchestratorFactory.make(
                profile: settingsManager.activeProfile,
                podcastManager: self,
                syncClient: syncClient
            )

            let conflicts = await EpisodeDiscoveryRunScope.$lease.withValue(runLease) {
                await orchestrator.sync(
                    podcastManager: self,
                    playerManager: playerManager,
                    downloadManager: downloadManager,
                    settingsManager: settingsManager,
                    conflictStrategy: strategy,
                    isBackground: isBackground
                )
            }
            guard self.discoveryCoordinator.isCurrent(runLease), self.discoveryOwnerKey == runLease.ownerKey else {
                return SyncRunOutcome(conflicts: [], completed: false)
            }
            
            // Duration-based auto-hide sweep (runs after sync to catch newly fetched episodes)
            if !Task.isCancelled {
                await autoHideUnplayedEpisodes(settingsManager: settingsManager, downloadManager: downloadManager,
                                               playerManager: playerManager)
            }

            // Once-per-cycle action-map sweep.
            //
            // `pruneActionMap()` was written, documented and unit tested — and never
            // called. Two green tests invoke it directly, so the rule was covered while
            // the map itself only ever grew: every position for every episode of every
            // podcast the user has ever unsubscribed from, decoded at launch, walked on
            // every pull, re-encoded on every persist. This is the single funnel every
            // sync trigger and every profile routes through, so it is where a
            // once-per-cycle sweep belongs.
            //
            // Gated like the sweep above: it rewrites the action-map file, and a write
            // straddling suspension is the 0xDEAD10CC class.
            if !Task.isCancelled {
                self.pruneActionMap()
            }
            // Alert delivery is awaited and last, after all profile data and local maintenance.
            // An interrupted alert remains durable for the next normal refresh.
            if !Task.isCancelled {
                await self.drainPendingNotificationWork(lease: runLease, settingsManager: settingsManager)
            }
            guard self.discoveryCoordinator.isCurrent(runLease), self.discoveryOwnerKey == runLease.ownerKey else {
                return SyncRunOutcome(conflicts: [], completed: false)
            }

            let outcome = SyncRunOutcome(conflicts: conflicts, completed: !Task.isCancelled && !self.serverHalfFailedThisCycle && self.discoveryBindingFailureRunID != runID,
                                         serverHalfFailed: self.serverHalfFailedThisCycle)
            // The Ultra-only after-sync pass is the one step that waits on a server that is not the listener's own, so it comes after
            // everything the listener is waiting for here, and after the outcome is settled: a cancel or a slow answer while it runs
            // cannot turn a finished sync into an unfinished one. At its budget it cancels its drains and returns without waiting
            // for them, so a Firebase token refresh in flight (not cancellable) never holds the sync past the budget: the cancelled
            // drain sends nothing when its token comes back (`YourPodsProClient` ends a cancelled request before the transport), and
            // a request already on the wire is cancelled by URLSession and may or may not have been received, which is accepted:
            // the entry stays owed and the routes it writes are idempotent. It is skipped by a cancelled pipeline or one whose
            // discovery lease moved on.
            if !Task.isCancelled { await self.afterSyncPass?() }
            return outcome
        }
        syncTask = task
        syncTaskIsBackground = isBackground
        syncTaskProfileId = activeProfileId
        return await withTaskCancellationHandler {
            await task.value
        } onCancel: {
            task.cancel()
        }
    }
    
    /// The network rule for automatic downloads right now.
    /// With no network monitor, downloads proceed on any network, the old safety fallback.
    func autoDownloadRoute(settingsManager: SettingsManager) -> DownloadRoute {
        guard let monitor = networkMonitor else {
            logger.debug("No network monitor available — allowing autodownload by default")
            return .start(cellularAllowed: true)
        }
        let route = DownloadRoute.decide(origin: .automatic, policy: settingsManager.autoDownloadNetworkPolicy,
                                         isExpensive: monitor.isExpensive, isConnected: monitor.isConnected,
                                         platform: .current)
        if route == .skip {
            logger.info("Autodownload skipped: policy=\(settingsManager.autoDownloadNetworkPolicy.rawValue), isExpensive=\(monitor.isExpensive)")
        }
        return route
    }

    // MARK: - Episode Queries
    
    /// The rows Recently Updated can show on the watch and CarPlay: unplayed, un-interacted, non-stale episodes of
    /// subscribed shows dated inside `RecentlyUpdatedFilter`'s 3-month window. One predicate fetch instead of faulting
    /// every subscribed show's episodes on the main actor; callers still pass the result through
    /// `RecentlyUpdatedFilter.filter`, which applies hidden-ness and the per-show ordering.
    ///
    /// Bounded by the predicate (unplayed, un-interacted, non-stale, last 3 months, store-wide), **not** by a row count,
    /// on purpose: no `fetchLimit` leaves the result unchanged. The filter guarantees each show's newest eligible row a
    /// slot however old it is inside the window, and hidden rows and other profiles' shows are dropped only after the
    /// fetch, so a newest-N cut could push a show out of Recently Updated.
    func recentlyUpdatedCandidates(now: Date = Date()) -> [Episode] {
        let cutoff = Calendar.current.date(byAdding: .month, value: -3, to: now) ?? now
        let undated = Date.distantPast
        let fetched: [Episode]
        do {
            // Same `??` form as `freshUnplayedCandidates` (on TestFlight since 26.10).
            fetched = try modelContext.fetch(FetchDescriptor<Episode>(predicate: #Predicate<Episode> {
                !$0.isPlayed && !$0.isInteracted && !$0.isStale && ($0.pubDate ?? undated) >= cutoff
            }))
        } catch {
            // A store that rejects the date term must not empty Recently Updated on the watch and CarPlay: retry with
            // the Bool-only shape `autoHideUnplayedEpisodes` uses; `RecentlyUpdatedFilter` applies the window anyway.
            logger.error("recentlyUpdatedCandidates: windowed fetch failed, retrying without the date term: \(error.localizedDescription)")
            do {
                fetched = try modelContext.fetch(FetchDescriptor<Episode>(predicate: #Predicate<Episode> {
                    !$0.isPlayed && !$0.isInteracted && !$0.isStale
                }))
            } catch {
                logger.error("recentlyUpdatedCandidates: fetch failed: \(error.localizedDescription)")
                return []
            }
        }
        let subscribed = Set(subscriptions.filter { $0.modelContext != nil && !$0.isDeleted }.map(\.url))
        return fetched.filter { episode in
            guard episode.modelContext != nil, !episode.isDeleted,
                  let podcast = episode.podcast, !podcast.isDeleted else { return false }
            return subscribed.contains(podcast.url)
        }
    }

    /// Every subscribed show's episode count, by feed URL, for one CarPlay Podcasts-tab build.
    ///
    /// One count query per show, matched on the show's identity. Measured on the simulator with 300 shows of 100
    /// episodes in an on-disk store: ~0.2 s, against ~0.55 s for the old `podcast.episodes.count` walk, ~0.45 s for one
    /// pass over every Episode row (which also registers them all in the main context), and ~1.7 s for counts matched on
    /// `podcast?.url` (a join per query). Nothing is materialized. A show whose identity query throws falls back to the
    /// URL match rather than showing zero.
    func episodeCountsBySubscribedPodcast() -> [String: Int] {
        var counts: [String: Int] = [:]
        for podcast in subscriptions where podcast.modelContext != nil && !podcast.isDeleted && counts[podcast.url] == nil {
            let id = podcast.persistentModelID
            let url = podcast.url
            if let count = try? modelContext.fetchCount(FetchDescriptor<Episode>(predicate: #Predicate {
                $0.podcast?.persistentModelID == id
            })) {
                counts[url] = count
            } else {
                counts[url] = (try? modelContext.fetchCount(FetchDescriptor<Episode>(predicate: #Predicate {
                    $0.podcast?.url == url
                }))) ?? 0
            }
        }
        return counts
    }

    func getEpisodes(for podcastUrl: String) -> [Episode] {
        let descriptor = FetchDescriptor<Episode>(
            predicate: #Predicate { $0.podcast?.url == podcastUrl },
            sortBy: [SortDescriptor(\.pubDate, order: .reverse)]
        )
        return (try? modelContext.fetch(descriptor)) ?? []
    }
    
    /// Checks if an episode is marked as played in SwiftData by its GUID.
    /// Used by post-sync queue cleanup to determine if queue items should be removed.
    ///
    /// One unindexed `FetchDescriptor<Episode>` per call — `Episode.guid` carries no
    /// index, so this is a full table scan. That is fine for the one-shot call sites
    /// (a single current item). Anything resolving a LIST of guids must use
    /// `playedStatus(forGuids:)` below rather than calling this in a loop; see the
    /// note there for what that cost N scans on the main actor.
    func isEpisodePlayed(guid: String) -> Bool {
        let descriptor = FetchDescriptor<Episode>(
            predicate: #Predicate { $0.guid == guid }
        )
        guard let episode = try? modelContext.fetch(descriptor).first else {
            return false  // No match in SwiftData — can't determine status
        }
        return episode.isPlayed
    }

    /// Per-guid materialization cap for the batched lookup below. `Episode.guid` is not
    /// indexed, so the scan itself is O(table) either way — this bounds only how many rows
    /// come back, which is what the malformed-feed case needs (thousands of rows sharing
    /// one guid). Sized generously per requested guid because the same guid legitimately
    /// appears on more than one `Podcast` row — a feed whose URL migrated, or two profiles
    /// subscribed to the same show — just never dozens of times.
    ///
    /// Tighter than `guidLookupCandidateLimit` (64) below on purpose, and the two are not
    /// inconsistent: that one bounds a WHOLE fetch for a single guid, this one is a
    /// per-guid share of a batch budget, so the absolute limit here is `guids.count × 16`.
    private static let playedStatusCandidatesPerGuid = 16

    /// Played status for a whole list of guids, in ONE fetch.
    ///
    /// **Why this exists.** `PlayerManager.clearPlayedEpisodesFromQueue` filtered Up Next
    /// with `queue.filter { !podcastManager.isEpisodePlayed(guid: $0.id) }` — one unindexed
    /// full-table scan per queue item, on this `@MainActor` type, once per sync cycle. The
    /// caller is unconditional in `ProSyncOrchestrator.syncPlaybackChain`, which runs on
    /// every foreground sync (`scenePhase == .active`) AND every `BGAppRefreshTask`, so the
    /// cost is O(queue size × library size) on the main thread at app open, with both
    /// factors user-controlled: at the ~3.3 ms per unindexed `Episode` scan measured on a
    /// 50k-row store, a 50-item queue is ~165 ms of main-thread blocking per sync.
    /// That is the shape the FRONTBOARD scene-create watchdog (0x8BADF00D) killed 26.9.0
    /// for; see `subscribedEpisode(guid:)` above and
    /// `EpisodeActionSyncService.canonicalActionKey(for:)`. One scan instead of N.
    ///
    /// **A missing guid is ABSENT from the result, never `false`.** This is the semantics
    /// of `isEpisodePlayed` returning `false` for "no match — can't determine status", and
    /// it is load-bearing: callers must read a miss as "leave the item alone". A caller
    /// that reads a miss as "not played" is correct; one that reads the map with `== false`
    /// to mean "keep" would silently delete every server-only queue item another device
    /// pushed. `PlayerManager` pins that with `!= true`.
    ///
    /// **Deliberately NOT subscription-scoped**, unlike `subscribedEpisode(guid:)`.
    /// `isEpisodePlayed` is a bare fetch today: it sees unsubscribed and other-profile
    /// rows, and post-sync cleanup has always cleared on that basis. Scoping this would
    /// change which queue items get removed, which is a behaviour change wearing a
    /// performance fix's clothes. The discrepancy is real and is pinned by a test so that
    /// closing it is a deliberate act.
    ///
    /// Ties mirror `isEpisodePlayed`'s `.first`: first row wins, in the fetch's natural
    /// unsorted order — the same order the per-guid scan walked. (Two rows sharing a guid
    /// and disagreeing on `isPlayed` is the only case where that is observable.)
    func playedStatus(forGuids guids: [String]) -> [String: Bool] {
        let guidSet = Set(guids)
        guard !guidSet.isEmpty else { return [:] }

        var descriptor = FetchDescriptor<Episode>(
            predicate: #Predicate { guidSet.contains($0.guid) }
        )
        descriptor.fetchLimit = guidSet.count * Self.playedStatusCandidatesPerGuid

        let rows: [Episode]
        do {
            rows = try modelContext.fetch(descriptor)
        } catch {
            // Deliberately NOT the whole-table fallback `episodes(withGuids:)` uses: a bare
            // `FetchDescriptor<Episode>()` here would materialize the entire library on the
            // main actor — it would BE the thing this function exists to prevent, on the
            // one path where we already know SwiftData is unhappy. Degrade to the old
            // per-guid scans instead: identical results, at the cost we used to pay.
            logger.error("playedStatus(forGuids:) predicate fetch failed: \(error.localizedDescription) — falling back to per-guid lookups")
            var fallback: [String: Bool] = [:]
            for guid in guidSet {
                let single = FetchDescriptor<Episode>(
                    predicate: #Predicate<Episode> { $0.guid == guid }
                )
                guard let episode = try? modelContext.fetch(single).first else { continue }
                fallback[guid] = episode.isPlayed
            }
            return fallback
        }

        var played: [String: Bool] = [:]
        played.reserveCapacity(guidSet.count)
        for episode in rows {
            // Reading a deleted model's persisted properties traps in
            // `_FullFutureBackingData`. A guarded-out row simply reads as "no row for this
            // guid", which every caller already handles — the same fallback the old
            // per-guid `.first` miss produced, except that one would have trapped.
            guard episode.modelContext != nil, !episode.isDeleted else { continue }
            let guid = episode.guid
            guard played[guid] == nil else { continue }   // first row wins, as `.first` did
            played[guid] = episode.isPlayed
        }
        return played
    }

    /// Pro and free Sync: the Up Next ids the server has marked finished, as applied by the
    /// pulls — played here, unless a local relisten is newer than the last window (the same
    /// rule the apply uses, so a genuine finish after a confirmed relisten still prunes).
    /// Empty elsewhere.
    func proFinishedUpNextIds(_ items: [QueueItem]) -> Set<String> {
        guard episodeActionSync.completionIsServerAuthoritative, !items.isEmpty else { return [] }
        let played = playedStatus(forGuids: items.map(\.id))
        let pulledAt = episodeActionSync.lastFetchedPulledAt
        return Set(items.filter { item in
            played[item.id] == true
                && !episodeActionSync.relistenSupersedesWindow(guid: item.id, audioUrl: item.audioUrl, pulledAt: pulledAt)
        }.map(\.id))
    }

    /// Pro: the launch/episode-change pull's window, applied to Up Next and a played
    /// current item. See the service method.
    @discardableResult
    func applyStagedPlayedState(forQueueItems items: [QueueItem], currentItem: QueueItem?) -> Int {
        episodeActionSync.applyStagedPlayedState(forQueueItems: items, currentItem: currentItem)
    }

    @discardableResult
    func applyStagedPlayedState(window: EpisodeActionSyncService.PulledWindow,
                                forQueueItems items: [QueueItem], currentItem: QueueItem?) -> Int {
        episodeActionSync.applyStagedPlayedState(window: window, forQueueItems: items, currentItem: currentItem)
    }

    /// gPodder: whether another app finished the loaded episode, on the action record.
    /// Weighs the longest duration known for it. See the service method.
    func finishedElsewhereForPlayback(_ item: QueueItem, liveDuration: TimeInterval?) -> Bool {
        let live = liveDuration.flatMap { $0.isFinite && $0 > 0 ? Int($0) : nil }
        return episodeActionSync.finishedElsewhereForPlayback(
            guid: item.id, audioUrl: item.audioUrl, knownDurations: [item.durationSeconds, live])
    }

    /// gPodder foreground sync: played state for the episodes RSS just inserted, which the
    /// action apply (run before RSS) could not reach. See the service method.
    @discardableResult
    func markNewEpisodesFinishedElsewhere(_ episodes: [Episode]) -> Int {
        episodeActionSync.markNewEpisodesFinishedElsewhere(episodes)
    }

    /// The pulled history's positions, for episodes the refresh just inserted. See the
    /// service method.
    @discardableResult
    func applyPositionsToNewEpisodes(_ episodes: [Episode]) -> Int {
        episodeActionSync.applyPositionsToNewEpisodes(episodes)
    }

    /// The Up Next ids a gPodder prune may remove. Two facts, both required: the Episode row
    /// is played (`== true`: a missing row is never pruned), AND the newest play-state action
    /// on record says the episode was finished.
    ///
    /// The second fact is what keeps a deliberate relisten. The played flag alone can't tell
    /// "finished in another app" from "played here, then re-added on purpose" — and on
    /// Nextcloud the re-add can't be told to the server as `new` (≥3.13.3 discards it), so
    /// it's recorded as a newer `play` at 0 (`recordRelistenMarker`), which this reads.
    ///
    /// Empty on Pro (the server owns completion and prunes through
    /// `clearPlayedEpisodesFromQueue`) and on Vault (no other device). One batched fetch;
    /// the skip-outro map reads each podcast's settings and never faults `.episodes`.
    func finishedUpNextIds(_ items: [QueueItem]) -> Set<String> {
        guard episodeActionSync.infersCompletionFromActionHistory, !items.isEmpty else { return [] }
        let played = playedStatus(forGuids: items.map(\.id))
        guard played.values.contains(true) else { return [] }

        var skipOutroByFeed: [String: Int] = [:]
        for podcast in subscriptions where podcast.modelContext != nil && !podcast.isDeleted {
            skipOutroByFeed[podcast.url] = podcast.effectiveSettings.skipOutroSeconds ?? 0
        }
        var finished: Set<String> = []
        for item in items where played[item.id] == true {
            if episodeActionSync.newestActionImpliesCompletion(
                guid: item.id, audioUrl: item.audioUrl,
                episodeDuration: item.durationSeconds,
                skipOutroSeconds: skipOutroByFeed[item.podcastUrl] ?? 0) {
                finished.insert(item.id)
            }
        }
        return finished
    }

    // MARK: - Auto-Queue Candidates
    
    func getAutoQueueCandidates(for podcast: Podcast, globalDefault: AutoQueueMode = .off) -> [Episode] {
        let mode = podcast.effectiveSettings.autoQueueMode ?? globalDefault
        guard mode != .off else { return [] }
        return freshUnplayedCandidates(for: podcast)
    }

    /// Episodes eligible for auto-queue / auto-download back-fill: not stale, not
    /// played, not interacted (persisted or this session), newer than the
    /// podcast's `markedPlayedBefore` back-catalog cutoff, and with audio.
    /// Sorted newest-first. Shared by `getAutoQueueCandidates` and
    /// `autoDownloadExistingEpisodes` so both apply identical filtering.
    private func freshUnplayedCandidates(for podcast: Podcast) -> [Episode] {
        let markedBefore = podcast.effectiveSettings.markedPlayedBefore
        let interacted = interactedKeys[podcast.url] ?? []
        let url = podcast.url

        // One fetch over stored attributes, bounded by the back-catalogue cut-off, instead of a walk of the show's
        // to-many relationship: this runs every sync for every opted-in show, right after the reconcile dropped the
        // relationship caches, so the walk read the show's every row from SQLite on the main actor.
        // Stale, played, interacted, discovery-pending and audio-less rows are left in the store. An undated episode
        // passes the cut-off, as it always has.
        let descriptor: FetchDescriptor<Episode>
        if let cutoff = markedBefore {
            let undated = Date.distantFuture
            descriptor = FetchDescriptor<Episode>(predicate: #Predicate<Episode> {
                $0.podcast?.url == url && !$0.isStale && !$0.isPlayed && !$0.isInteracted
                    && $0.pendingDiscoveryData == nil && $0.audioUrl != nil && ($0.pubDate ?? undated) > cutoff
            })
        } else {
            descriptor = FetchDescriptor<Episode>(predicate: #Predicate<Episode> {
                $0.podcast?.url == url && !$0.isStale && !$0.isPlayed && !$0.isInteracted
                    && $0.pendingDiscoveryData == nil && $0.audioUrl != nil
            })
        }
        let fetched: [Episode]
        do {
            fetched = try modelContext.fetch(descriptor)
        } catch {
            logger.error("freshUnplayedCandidates: fetch failed for \(url): \(error.localizedDescription)")
            return []
        }

        // What the store cannot see.
        return fetched.filter { episode in
            // Reading a deleted model's persisted properties traps.
            guard episode.modelContext != nil, !episode.isDeleted else { return false }
            // Skip if shelved. Hiding used to write `isPlayed = true`, so the
            // played filter caught these for free; now that shelving no longer
            // forges a play, the back catalogue a user hid would otherwise be
            // eligible for auto-queue and auto-download.
            guard !episodeActionSync.isHidden(guid: episode.guid) else { return false }
            // Skip if interacted this session (in-memory, covers current session before SwiftData save)
            return !interacted.contains(episode.guid)
        }.sorted(by: episodesByFeedOrder)
    }
    
    /// Auto-queue the most recent unplayed episode for each subscription.
    /// This covers the initial subscribe case — only the latest episode is queued,
    /// not the entire back-catalog. Future new episodes are handled by refreshAllFeeds().
    /// Extracted for testability — called by refreshAndSync.
    func autoQueueExistingEpisodes(playerManager: PlayerManager, settingsManager: SettingsManager) {
        let globalDefault = settingsManager.defaultAutoQueueMode
        for podcast in subscriptions {
            let candidates = getAutoQueueCandidates(for: podcast, globalDefault: globalDefault)
            // Only queue the most recent episode (candidates are sorted newest-first)
            guard let mostRecent = candidates.first else { continue }
            let mode = podcast.effectiveSettings.autoQueueMode ?? globalDefault
            playerManager.addToQueue([mostRecent], playNext: mode == .priority)
        }
    }

    /// Auto-download already-present unplayed episodes for subscriptions that
    /// have auto-download enabled, up to the per-podcast episode limit.
    ///
    /// Parallels `autoQueueExistingEpisodes`. The new-episode path in
    /// `processNewEpisodes` only downloads episodes a refresh just discovered, so
    /// without this, *enabling* "Download New Episodes" on a podcast that already
    /// has unplayed episodes — or subscribing — downloaded nothing until the next
    /// brand-new episode published. This back-fills the most-recent unplayed
    /// episodes (newest-first) up to `autoDownloadEpisodeLimit`
    /// (defaulting to `defaultAutoDownloadExistingLimit` when unset), gated by the
    /// same network policy and played/interacted/back-catalog filters.
    func autoDownloadExistingEpisodes(downloadManager: DownloadManager, settingsManager: SettingsManager) {
        guard case .start(let cellularAllowed) = autoDownloadRoute(settingsManager: settingsManager) else { return }
        guard !Task.isCancelled else {
            logger.info("autoDownloadExistingEpisodes cancelled — skipping the storage limit and auto-download")
            return
        }
        downloadManager.enforceStorageLimit()
        guard !downloadManager.autoDownloadsPausedForStorage else {
            logger.info("Autodownload skipped: storage limit reached")
            return
        }
        let globalDefault = settingsManager.defaultAutoDownload
        for podcast in subscriptions {
            let settings = podcast.effectiveSettings
            let shouldDownload = settings.autoDownloadNewEpisodes ?? globalDefault
            guard shouldDownload else { continue }
            let limit = settings.autoDownloadEpisodeLimit ?? Self.defaultAutoDownloadExistingLimit
            guard limit > 0 else { continue }
            let candidates = freshUnplayedCandidates(for: podcast).prefix(limit)
            for episode in candidates {
                guard !downloadManager.isDownloaded(episode.guid),
                      let request = DownloadRequest.make(episode: episode, p3Default: settingsManager.p3Enabled) else {
                    continue
                }
                downloadManager.download(request, cellularAllowed: cellularAllowed)
            }
        }
    }
    
    /// Update listen progress for an episode during playback.
    /// Called periodically by PlayerManager to keep the SwiftData model in sync with audio position.
    ///
    /// The in-memory model (`episode.listenedSeconds`) is updated immediately so SwiftUI
    /// progress bars stay responsive. Disk persistence (`modelContext.save()`) is throttled
    /// to `progressSaveInterval` (60s) to stay within the iOS disk write budget.
    /// Critical save points (pause, backgrounding, episode completion) call
    /// `flushProgressToDisk()` to bypass the throttle.
    func updateEpisodeProgress(podcastUrl: String, episodeGuid: String, position: Int) {
        // A bounded fetch, never `podcast.episodes`: this fires every 5 s of playback, and after each sync
        // `refreshAllFromStore` drops the relationship cache, so walking the relationship re-faulted every Episode
        // of the show on the main actor and then scanned them linearly on every tick after.
        guard let episode = subscribedEpisodeForProgress(guid: episodeGuid, podcastUrl: podcastUrl) else { return }
        recordEpisodeProgress(episode, position: position)
    }

    /// The episode a progress write targets: `guid` in the subscribed show `podcastUrl`, or nil when the show is not
    /// subscribed. One bounded fetch on the main actor, so a caller on a repeating path keeps the result
    /// (`PlayerManager.progressTarget(for:)`) instead of asking again.
    func subscribedEpisodeForProgress(guid: String, podcastUrl: String) -> Episode? {
        guard subscriptions.contains(where: { $0.url == podcastUrl }) else { return nil }
        return episode(guid: guid, ofSubscribedPodcast: podcastUrl)
    }

    /// Writes `position` to an episode the caller resolved with `subscribedEpisodeForProgress`: memory at once, disk on
    /// the `progressSaveInterval` throttle.
    func recordEpisodeProgress(_ episode: Episode, position: Int) {
        guard episode.listenedSeconds != position else { return }

        // Always update in-memory — SwiftUI observes this immediately
        episode.listenedSeconds = position
        
        // Throttle disk saves to reduce SQLite write pressure.
        // Critical save points (background, pause) call flushProgressToDisk() directly.
        let now = Date()
        guard now.timeIntervalSince(lastProgressSaveTime) >= Self.progressSaveInterval else { return }
        lastProgressSaveTime = now
        modelContext.safeSave()
        
        // Budget monitoring — log periodically so device logs show if we approach limits
        progressSaveCount += 1
        if progressSaveCount % 60 == 0 {
            logger.info("Progress save budget: \(self.progressSaveCount) saves this session")
        }
    }
    
    /// How many times the progress path has fetched an `Episode`. A test seam: the 5 s tick must fetch once per loaded item.
    @ObservationIgnored private(set) var progressEpisodeFetches = 0

    /// The episode with `guid` in the subscribed podcast `podcastUrl`: one fetch, capped by `fetchLimit`, and no
    /// to-many fault. The feed is part of the predicate because two feeds can carry the same guid.
    private func episode(guid: String, ofSubscribedPodcast podcastUrl: String) -> Episode? {
        progressEpisodeFetches += 1
        var descriptor = FetchDescriptor<Episode>(
            predicate: #Predicate<Episode> { $0.guid == guid && $0.podcast?.url == podcastUrl })
        descriptor.fetchLimit = 1
        guard let episode = try? modelContext.fetch(descriptor).first,
              episode.modelContext != nil, !episode.isDeleted else { return nil }
        return episode
    }

    /// Force-save any dirty progress to disk, bypassing the throttle.
    /// Called on pause, backgrounding, and episode completion to ensure
    /// no position data is lost if the app is killed.
    func flushProgressToDisk() {
        if modelContext.safeSave() {
            lastProgressSaveTime = Date()
        }
    }
    
    /// Test-only: override lastProgressSaveTime to simulate time passing.
    func testOverrideLastProgressSaveTime(_ date: Date) {
        lastProgressSaveTime = date
    }
    
    /// Update episode progress by guid only (used for conflict resolution where podcastUrl is unknown).
    /// - Parameter forwardOnly: when true, a position at or behind the stored value is ignored so a
    ///   stale/behind device (e.g. the watch) can never rewind progress.
    func updateEpisodeProgressByGuid(episodeGuid: String, position: Int, forwardOnly: Bool = false) {
        guard let episode = subscribedEpisode(guid: episodeGuid) else { return }
        if forwardOnly && position <= episode.listenedSeconds {
            Logger(subsystem: "com.yourpods", category: "watch")
                .debug("Skipped watch position \(position)s ≤ stored \(episode.listenedSeconds)s for \(episodeGuid)")
            return
        }
        guard episode.listenedSeconds != position else { return }
        episode.listenedSeconds = position
        modelContext.safeSave()
    }

    /// Candidate cap for the guid lookup below. A guid identifies at most a handful of rows
    /// in any sane library; the cap bounds only the malformed-feed case, which is precisely
    /// the one that must not be allowed to become a whole-table read again.
    nonisolated static let guidLookupCandidateLimit = 64

    /// Find an episode by guid, scoped to subscribed podcasts, without faulting the library.
    ///
    /// **Why this is a fetch and not a loop.** This replaced
    /// `for podcast in subscriptions { podcast.episodes.first(where:) }`. Each
    /// `podcast.episodes` access is a SwiftData to-many fault, so that loop cost one SQL
    /// fetch per podcast and materialized every `Episode` row — and it ran on this
    /// `@MainActor` type on a repeating path: `PlayerManager.updateProgress(episodeId:position:)`
    /// calls the caller unconditionally from the WatchConnectivity `update_progress` handler,
    /// which the watch sends every 10–30s for the whole of a Watch playback session. Worse,
    /// the caller writes (`safeSave()`) straight afterwards, so a slow traversal dragged a
    /// store write along behind it. That is the shape that got 26.9.0 killed by the
    /// scene-create watchdog on a different path — see `canonicalActionKey(for:)` in
    /// `EpisodeActionSyncService` and `MainActorLibraryTraversalGuardTests`.
    ///
    /// The subscription scoping is deliberate, not incidental: the old loop only ever saw
    /// episodes of subscribed podcasts, while a bare `FetchDescriptor<Episode>` also sees
    /// unsubscribed and other-profile rows. Ties resolve as the loop did — it returned on the
    /// first subscribed podcast holding the guid, so the earliest podcast in `subscriptions`
    /// order wins.
    ///
    /// Loaded subscription identities only; never traverse the episodes relationship.
    var noteEpisodeSubscriptionIDs: [PersistentIdentifier] {
        subscriptions.filter { $0.modelContext != nil && !$0.isDeleted }.map(\.persistentModelID)
    }

    /// Note appearance uses values from an isolated context, not a main-context fetch.
    func noteEpisodeSnapshot(guid: String?, using injectedLookup: NoteEpisodeLookup? = nil) async -> NoteEpisodeSnapshot? {
        let ids = noteEpisodeSubscriptionIDs
        let lookup = injectedLookup ?? NoteEpisodeLookup(container: modelContext.container)
        // Notification delivery is synchronous on the saving thread. Only this
        // Sendable lock crosses that boundary, never a model or ModelContext.
        // A save can clear deletedModelsArray before the actor result resumes.
        let savedDuringLookup = OSAllocatedUnfairLock(initialState: false)
        let observer = NotificationCenter.default.addObserver(forName: ModelContext.didSave,
                                                              object: nil, queue: nil) { _ in
            savedDuringLookup.withLock { $0 = true }
        }
        defer { NotificationCenter.default.removeObserver(observer) }
        guard let value = try? await lookup.resolve(guid: guid, subscriptionIDs: ids),
              !Task.isCancelled, !savedDuringLookup.withLock({ $0 }) else { return nil }
        // deletedModelsArray is pending local bookkeeping, not a fetch. Persisted
        // deletions before the read are seen by its fresh context; a save while
        // suspended conservatively drops this value, even for unrelated saves.
        let deleted = Set(modelContext.deletedModelsArray.map(\.persistentModelID))
        guard NoteEpisodeLink.isCurrent(value, expected: ids, current: noteEpisodeSubscriptionIDs,
                                        deleted: deleted) else { return nil }
        return value
    }

    /// The newest library episode of the followed podcast `podcastID` among `guids`, read off the main actor
    /// (`NoteEpisodeLookup.newestEpisode`). Nil when the read was interrupted, as `noteEpisodeSnapshot` gives up: a save landed
    /// while it was suspended, the caller was cancelled, or the podcast is no longer a live subscription. Callers retry through
    /// `NoteEpisodeLink.resolving`.
    func newestLibraryEpisode(inPodcast podcastID: PersistentIdentifier, amongGuids guids: Set<String>,
                              using injectedLookup: NoteEpisodeLookup? = nil) async -> NewestLibraryEpisode? {
        let lookup = injectedLookup ?? NoteEpisodeLookup(container: modelContext.container)
        let savedDuringLookup = OSAllocatedUnfairLock(initialState: false)
        let observer = NotificationCenter.default.addObserver(forName: ModelContext.didSave,
                                                              object: nil, queue: nil) { _ in
            savedDuringLookup.withLock { $0 = true }
        }
        defer { NotificationCenter.default.removeObserver(observer) }
        guard let value = try? await lookup.newestEpisode(inPodcast: podcastID, amongGuids: guids),
              !Task.isCancelled, !savedDuringLookup.withLock({ $0 }) else { return nil }
        let deleted = Set(modelContext.deletedModelsArray.map(\.persistentModelID))
        guard noteEpisodeSubscriptionIDs.contains(podcastID), !deleted.contains(podcastID) else { return nil }
        return value
    }

    /// **Not private, on purpose.** Main-context guid→Episode consumers share this
    /// ranking. The note editor uses the isolated value lookup above with the same
    /// bound and subscription order. Two call sites resolving the same guid by two different routes is not
    /// merely duplication: `.onOpenURL` decides whether an episode is known and
    /// `ContentView`'s `deepLinkEpisode` sheet then re-resolves it to display, and when
    /// those two used different expressions they could disagree — the first says yes, the
    /// second finds nothing, and the user lands on "This episode isn't available." One
    /// function means that disagreement is not expressible.
    func subscribedEpisode(guid: String) -> Episode? {
        subscribedEpisode(guid: guid, inFeed: nil)
    }

    /// The episode with exactly this feed URL and GUID, among the podcasts this profile is subscribed to.
    ///
    /// Two subscribed feeds can share a GUID (a show and its mirror or ad-free twin), and `subscribedEpisode(guid:)`
    /// then answers with whichever ranks first. A caller that was given the feed (a Control Center media
    /// suggestion donates `<feedURL>|<guid>`) must not play the other feed's copy, so it asks here; the same
    /// bounded predicate fetch and subscription scoping apply, and a feed with no such GUID answers nil.
    func subscribedEpisode(feedURL: String, guid: String) -> Episode? {
        subscribedEpisode(guid: guid, inFeed: feedURL)
    }

    /// The episode a Control Center media suggestion names. A composite `<feedURL>|<guid>` resolves exactly and a
    /// miss stays a miss when its feed is subscribed (falling back to the bare GUID would play the other feed's
    /// copy, which is the bug); a bare GUID, from a donation made by an older build, keeps the lowest-ranked-
    /// subscription rule, and so does a composite whose head names no subscribed feed (a legacy URL-shaped GUID that
    /// contains a pipe).
    func subscribedEpisode(forMediaItemIdentifier identifier: String) -> Episode? {
        switch MediaItemReference.parse(identifier) {
        case .episode(let feedURL, let guid):
            if let episode = subscribedEpisode(feedURL: feedURL, guid: guid) { return episode }
            // The head names a subscribed feed that lacks the episode: a miss, never another feed's copy. If it names
            // no subscribed feed at all, the whole string may be a legacy URL-shaped GUID that contains a pipe.
            guard !subscriptions.contains(where: { $0.url == feedURL }) else { return nil }
            return subscribedEpisode(guid: identifier)
        case .legacyGUID(let guid): return subscribedEpisode(guid: guid)
        }
    }

    private func subscribedEpisode(guid: String, inFeed feedURL: String?) -> Episode? {
        var descriptor = FetchDescriptor<Episode>(predicate: #Predicate<Episode> { $0.guid == guid })
        descriptor.fetchLimit = Self.guidLookupCandidateLimit
        guard let candidates = try? modelContext.fetch(descriptor), !candidates.isEmpty else {
            return nil
        }

        var rank: [PersistentIdentifier: Int] = [:]
        for (position, podcast) in subscriptions.enumerated()
        where podcast.modelContext != nil && !podcast.isDeleted {
            if rank[podcast.persistentModelID] == nil {
                rank[podcast.persistentModelID] = position
            }
        }

        var best: (episode: Episode, rank: Int)?
        for episode in candidates {
            // Reading a deleted model's persisted properties traps in `_FullFutureBackingData`,
            // the same hazard the old loop guarded against.
            guard episode.modelContext != nil, !episode.isDeleted,
                  let podcast = episode.podcast, !podcast.isDeleted,
                  feedURL == nil || podcast.url == feedURL,
                  let position = rank[podcast.persistentModelID] else { continue }
            if let current = best, position >= current.rank { continue }
            best = (episode, position)
        }
        return best?.episode
    }

    /// Is `guid` an episode of a podcast this profile is subscribed to?
    ///
    /// **Why this is not a `subscriptions.contains { ... }` walk.** That is what
    /// `YourPodsApp`'s `.onOpenURL` deep-link handler ran, and it sits on the APP-OPEN path:
    /// a cold launch from a `yourpods://episode?…` link delivers the URL inside the
    /// FRONTBOARD scene-create window, next to `performStartupSave()` — an ~11-second
    /// per-podcast write pass on the same SQLite store. Each podcast's to-many relationship
    /// access is a SwiftData fault, so that shape cost one SQL fetch per podcast and
    /// materialized every `Episode` row of each one it touched.
    ///
    /// The `contains` short-circuit made it look cheap and did the opposite: it exits early
    /// only on a HIT, and `DeepLinkRouter.resolve` consults this BEFORE any feed fetch — so a
    /// link to an episode the user does not have, which is the normal shape of a link someone
    /// shared, walked the entire library and only then went to the network. Same crash class
    /// as `canonicalActionKey(for:)` and `subscribedEpisode(guid:)` above, in the one window
    /// where the watchdog is already counting: 26.9.0, 0x8BADF00D.
    ///
    /// Delegates to `subscribedEpisode(guid:)` so that this answer and the sheet that
    /// consumes it cannot disagree — see the note on that function.
    func isEpisodeKnown(guid: String) -> Bool {
        subscribedEpisode(guid: guid) != nil
    }

    func markEpisodeAsInteracted(_ podcastUrl: String, _ episodeGuid: String, deferSave: Bool = false) {
        var keys = interactedKeys[podcastUrl] ?? []
        keys.insert(episodeGuid)
        interactedKeys[podcastUrl] = keys
        
        // Also update the SwiftData model so HomeView's recentEpisodes filter sees the change. One bounded fetch: the
        // show's to-many relationship faults its whole list and can be stale after a background insert.
        let episode = subscriptions.contains(where: { $0.url == podcastUrl })
            ? episode(guid: episodeGuid, ofSubscribedPodcast: podcastUrl) : nil
        if let episode {
            episode.isInteracted = true
            if !deferSave {
                modelContext.safeSave()
            }
        }
    }
    
    /// Watch commands carry only an episode guid (no podcastUrl). Resolve it via
    /// `episodes(withGuids:)` and delegate to the standard mark-played pipeline
    /// (persisted flag + action outbox + server push) — never reimplement completion
    /// semantics here.
    /// - Parameter eventTime: when the completion was OBSERVED.
    ///   Defaults to `Date()` for the common case (a live watch command), but the
    ///   watch bridge forwards the watch's own observation time when it has one —
    ///   see `markEpisodeAsPlayed(podcastUrl:episodeGuid:eventTime:)`.
    /// - Returns: `true` if an episode was found and routed, `false` if the guid is unknown.
    @discardableResult
    func markEpisodeAsPlayedByGuid(_ guid: String, eventTime: Date = Date()) -> Bool {
        guard let episode = episodes(withGuids: [guid]).first,
              let podcastUrl = episode.podcast?.url else {
            logger.debug("markEpisodeAsPlayedByGuid: no episode for guid \(guid)")
            return false
        }
        markEpisodeAsPlayed(podcastUrl: podcastUrl, episodeGuid: guid, eventTime: eventTime)
        return true
    }

    /// The Watch bridge calls this for an action naming an episode this phone does not have: one
    /// the Watch found by reading the feed itself. It is applied once a refresh brings the episode
    /// in (`applyPendingWatchActions`). Only for a feed this profile subscribes to.
    /// - Returns: whether the action was kept.
    @discardableResult
    func rememberWatchAction(_ action: PendingWatchAction) -> Bool {
        guard subscriptions.contains(where: { $0.url == action.feedUrl }) else {
            logger.debug("Watch \(action.kind.rawValue) for \(action.guid): feed not subscribed — not kept")
            return false
        }
        pendingWatchActions.record(action)
        logger.info("Kept Watch \(action.kind.rawValue) for \(action.guid) until its episode arrives")
        return true
    }

    /// Applies Watch actions kept by `rememberWatchAction` to episodes a refresh has now brought in.
    /// Called at the end of `refreshAllFeeds()`, so it runs for every profile, foreground and
    /// background, before `processNewEpisodes`: an episode finished on the Watch is not auto-queued.
    /// A completion goes through `markEpisodeAsPlayed`, the same one a tap on the phone makes, with
    /// the Watch's own time. A position is forward-only and stays local, like a live Watch position.
    /// Only for a feed this profile still subscribes to. An entry is removed only once a save has
    /// put its effect on disk; until then each refresh applies it again. That repeats nothing, since
    /// a position is forward-only and a played episode is skipped, except after a save that rolled
    /// back: its completion is then sent again, with the same event time.
    func applyPendingWatchActions() {
        let kept = pendingWatchActions.entries()
        guard !kept.isEmpty else { return }
        // Only for a feed this profile still subscribes to: a profile switch or an unsubscribe leaves
        // entries behind to expire. Filtered before the Episode scan, so they cost nothing.
        let subscribed = Set(subscriptions.map(\.url))
        let pending = kept.filter { subscribed.contains($0.feedUrl) }
        guard !pending.isEmpty else { return }
        let found = episodes(withGuids: pending.map(\.guid))
        // Guids are unique per podcast only: the episode must be in the feed the Watch read.
        let matched: [(action: PendingWatchAction, episode: Episode)] = pending.compactMap { action in
            guard let episode = found.first(where: {
                $0.modelContext != nil && !$0.isDeleted && $0.guid == action.guid && $0.podcastUrl == action.feedUrl
            }) else { return nil }
            return (action, episode)
        }
        guard !matched.isEmpty else { return }
        // Positions before completions, so a completion of the same episode is applied last.
        let ordered = matched.filter { $0.action.kind == .updateProgress } + matched.filter { $0.action.kind == .markAsPlayed }
        for (action, episode) in ordered {
            guard !Task.isCancelled else { break }
            switch action.kind {
            case .updateProgress:
                if let position = action.position, !episode.isPlayed, position > episode.listenedSeconds {
                    episode.setListenedSecondsIfChanged(position)
                }
            case .markAsPlayed:
                if !episode.isPlayed {
                    markEpisodeAsPlayed(podcastUrl: action.feedUrl, episodeGuid: action.guid,
                                        eventTime: action.eventTime)
                }
            }
        }
        guard !Task.isCancelled else {
            logger.warning("Kept Watch actions not finished (cancelled) — the next refresh applies the rest")
            return
        }
        // An entry goes only once the saved store shows its effect. A declined save leaves the edits
        // unsaved; a save that throws leaves them pending, or, on an Objective-C exception, rolls
        // back every pending edit, positions set above included.
        guard modelContext.safeSave() else {
            logger.error("Kept Watch actions not saved — keeping them for the next refresh")
            return
        }
        let applied = matched.filter { action, episode in
            guard episode.modelContext != nil, !episode.isDeleted else { return false }
            switch action.kind {
            case .updateProgress: return episode.isPlayed || (action.position ?? 0) <= episode.listenedSeconds
            case .markAsPlayed: return episode.isPlayed
            }
        }.map { $0.action }
        pendingWatchActions.remove(applied)
        if !applied.isEmpty {
            logger.info("Applied \(applied.count) kept Watch action(s) to episodes the refresh brought in")
        }
    }

    /// Mark an episode as fully played (syncs with gPodder and marks as interacted).
    ///
    /// - Parameter eventTime: when the completion was OBSERVED, never when this push
    ///   happens to be built — the sync contract. Defaults to `Date()`, which is
    ///   correct for the ~9 phone-local UI call sites (tapping "Mark Played" IS the
    ///   observation). The Apple Watch bridge is the one caller that must NOT use
    ///   the default — it forwards `transferUserInfo`, which is queued and NOT
    ///   superseded, so a completion the watch observed during an offline run can
    ///   arrive here hours later. Stamping it with the phone's receipt time (the old
    ///   behavior) could wrongly outrank a genuinely later event on another device
    ///   (e.g. a relisten started on web). Drives BOTH `EpisodeAction.timestamp` and
    ///   `PendingCompletion.eventTime` so they can't drift apart — they used to be
    ///   derived separately.
    /// - Parameter fallbackAudioUrl: the caller's own copy of the audio URL (a queue
    ///   item's), used when the episode is not in the local store. Without it the
    ///   completion went out with `episodeUrl: ""`, which the server rejects every time.
    func markEpisodeAsPlayed(podcastUrl: String, episodeGuid: String, eventTime: Date = Date(), fallbackAudioUrl: String? = nil) {
        // Mark as interacted locally
        markEpisodeAsInteracted(podcastUrl, episodeGuid)

        // Find the episode to get its audio URL and duration. Uses the same
        // `episodes(withGuids:)` FetchDescriptor lookup as markEpisodeAsPlayedByGuid
        // instead of `subscriptions.first{...}.episodes.first{...}` relationship
        // traversal — a watch `mark_as_played` command can race a background
        // refresh, and the Podcast.episodes relationship cache can be stale after
        // cross-context writes, silently no-op'ing this call (isPlayed never set)
        // while the surrounding EpisodeAction/PendingCompletion still fire. This
        // is defensive consistency of lookup mechanics ONLY — per repo memory
        // `feed-refresh-reconcile-mechanics`, an `episodes(withGuids:)` change was
        // already tried and REFUTED as a fix for the separate "feeds not
        // updating" bug; this change makes no such claim.
        // Guids are unique per podcast only: prefer the named podcast's episode. The fallback keeps
        // today's behaviour for a caller whose podcastUrl is stale (a QueueItem snapshot after a feed move).
        let candidates = episodes(withGuids: [episodeGuid])
        let episode = candidates.first(where: { $0.podcastUrl == podcastUrl }) ?? candidates.first

        // Read the playhead BEFORE completion overwrites it with the duration. It is the
        // only observed position available for a feed that declares no duration, and
        // without it the completion outbox had nothing to send but `0` (see
        // `PendingCompletion.positionSec`).
        let observedPosition = episode?.listenedSeconds

        // Capture BEFORE this action's own mutation two lines down — the seed below
        // (right before the completion enqueue) needs the value that was true when the user
        // tapped, not what this method is about to make true.
        let wasPlayedBeforeThisAction = episode?.isPlayed ?? false

        // Update model
        episode?.isPlayed = true
        if let total = episode?.durationSeconds {
            episode?.listenedSeconds = total
        }
        modelContext.safeSave()
        // A playlist add still pending for it would un-complete it on every device. With or without a stored row.
        playerManager?.noteEpisodesMarkedPlayed([episodeGuid])
        
        let audioUrl = episode?.audioUrl ?? fallbackAudioUrl ?? ""
        // A feed with no <itunes:duration> leaves durationSeconds nil forever —
        // it is never backfilled from the loaded asset. Falling back to `0` here
        // pushed positionSec: 0 to the server via the EpisodeAction below, erasing
        // a real playhead. `observedPosition` (captured above, before the
        // isPlayed/listenedSeconds overwrite) is the same fallback already used for
        // PendingCompletion.positionSec just below — the honest last-known position.
        let total = episode?.durationSeconds ?? observedPosition ?? 0

        let action = EpisodeAction(
            podcast: podcastUrl,
            episode: audioUrl,
            guid: episodeGuid,
            action: "play",
            timestamp: Int(eventTime.timeIntervalSince1970),
            position: total,
            started: 0,
            total: total,
            device: InstallIdentity.installId
        )
        
        Task {
            await sendEpisodeAction(action)
        }
        
        // Push completed=true to Pro server via the durable completion outbox.
        // Previously used `Task { try? await syncClient.syncPlayback(...) }` which
        // silently dropped on App Check 403 / network / background cancellation.
        // Enqueuing ensures the push is retried on the next sync cycle. Only a YourPods profile drains that outbox; on
        // gPodder the `play` at `position == total` above is the completion.
        if episodeActionSync.queuesCompletionsForUpload {
            let pending = PendingCompletion(
                podcastUrl: podcastUrl,
                episodeUrl: audioUrl,
                episodeGuid: episodeGuid,
                durationSec: Double(total),
                eventTime: eventTime,
                // A known duration means the episode is at its end, which is what the local
                // model was just set to. Without one, the last observed playhead is the
                // honest answer — anything else invents a position the user never reached.
                positionSec: episode?.durationSeconds.map(Double.init)
                    ?? observedPosition.map(Double.init),
                // What the web player lists the row as (S10a). Nil when the episode is not in the store.
                title: episode?.title, podcastTitle: episode?.podcast?.title,
                artUrl: episode?.imageUrl ?? episode?.podcast?.logoUrl
            )
            // Seed the CAS baseline's `syncedCompleted` to the
            // PRE-action value now, at the tap — before the completion push (which can still
            // be lost to a failed drain, though the outbox retries it). If a later compare-and-set
            // conflict lands before this push is acked, `resolveCompleted` sees
            // `local.completed(true) != baseline.syncedCompleted(false)` and attributes the
            // completion to this device — the exemption the contract requires.
            playerManager?.playbackBaselines.seedCompleted(episodeUrl: audioUrl, preActionValue: wasPlayedBeforeThisAction)
            enqueueCompletion(pending)
        }
        
        handleDownloadCleanup(for: episodeGuid, podcastUrl: podcastUrl)
        
        logger.info("Marked episode \(episodeGuid) as played")
    }
    
    /// Mark an episode as played locally (sets isPlayed flag only, no server action).
    /// Used by handleEpisodeCompleted which sends its own EpisodeAction separately.
    func markEpisodePlayedLocally(podcastUrl: String, episodeGuid: String) {
        // Deferred: the one save below commits the interacted flag with the played flag.
        markEpisodeAsInteracted(podcastUrl, episodeGuid, deferSave: true)

        let episode = subscriptions.contains(where: { $0.url == podcastUrl })
            ? episode(guid: episodeGuid, ofSubscribedPodcast: podcastUrl) : nil
        if let episode {
            episode.isPlayed = true
            modelContext.safeSave()
            logger.info("Marked episode \(episodeGuid) as played (local only)")
        }
        // Outside the block, as the download cleanup is: a playlist add still pending for it would un-complete it.
        playerManager?.noteEpisodesMarkedPlayed([episodeGuid])
        
        // Outside the block: a download of a show with no library row still finishes.
        handleDownloadCleanup(for: episodeGuid, podcastUrl: podcastUrl)
    }
    
    /// Clears the local played state for an episode without any server call.
    /// Used internally so that callers that already handle the server call
    /// (e.g. addToQueue via /queue/add which server-side un-completes)
    /// don't need to issue a redundant uncompletePlayback POST.
    func markEpisodeAsUnplayedLocally(podcastUrl: String, episodeGuid: String) {
        let episode = subscriptions.contains(where: { $0.url == podcastUrl })
            ? episode(guid: episodeGuid, ofSubscribedPodcast: podcastUrl) : nil
        episode?.markUnplayedIfNeeded()
        modelContext.safeSave()
    }

    /// Mark an episode as unplayed (resets position)
    func markEpisodeAsUnplayed(podcastUrl: String, episodeGuid: String) {
        markEpisodeAsUnplayed(podcastUrl: podcastUrl, episodeGuid: episodeGuid, unmarkedAt: Date(), batch: nil)
    }

    /// - Parameters:
    ///   - unmarkedAt: the listener's act: the stamp of the un-complete, whether it is sent now or replayed by a later sync.
    ///   - batch: the multi-select this episode belongs to. It has recorded the owed un-complete itself, in one write for the
    ///     whole selection, and clears what landed in one more. `nil` records and clears this episode's own.
    private func markEpisodeAsUnplayed(podcastUrl: String, episodeGuid: String, unmarkedAt: Date,
                                       batch: EpisodeActionSyncService.UncompleteBatch?) {
        let episode = subscriptions.contains(where: { $0.url == podcastUrl })
            ? episode(guid: episodeGuid, ofSubscribedPodcast: podcastUrl) : nil

        // Capture BEFORE the local mutation just below — the seed further down needs
        // the value that was true when the user tapped, not what this method is about to
        // make true.
        let wasPlayedBeforeThisAction = episode?.isPlayed ?? false

        // Shared local mutation (churn-guarded via markUnplayedIfNeeded)
        markEpisodeAsUnplayedLocally(podcastUrl: podcastUrl, episodeGuid: episodeGuid)

        let audioUrl = episode?.audioUrl ?? ""
        // Before any server call: a window pulled before the server hears of this must not
        // re-mark it played.
        episodeActionSync.noteLocalRelisten(guid: episodeGuid, audioUrl: audioUrl)
        // Durable at the tap, outside `if let syncClient` so a paused profile keeps it for when sync resumes. A multi-select
        // recorded all of its own, in one write, before its first episode got here.
        if batch == nil {
            recordOwedUncomplete(guid: episodeGuid, podcastUrl: podcastUrl, episodeUrl: audioUrl, stamp: unmarkedAt)
        }

        if (syncClient as? GPodderClient)?.flavor == .nextcloud {
            // Nextcloud ≥3.13.3 answers a `new` upload 200 and discards it, so the finish it
            // keeps re-marked the episode played on the next Force Pull. The relisten marker
            // replaces that row.
            recordRelistenMarker(podcastUrl: podcastUrl, guid: episodeGuid, audioUrl: audioUrl)
        } else {
            // gPodder path: emit action:"new" outbox row
            let action = EpisodeAction(
                podcast: podcastUrl,
                episode: audioUrl,
                guid: episodeGuid,
                action: "new",
                timestamp: Int(Date().timeIntervalSince1970),
                position: 0,
                started: 0,
                total: episode?.durationSeconds ?? 0,
                device: InstallIdentity.installId
            )

            Task {
                await sendEpisodeAction(action)
            }
        }

        // Pro path: propagate the un-complete so other devices clear played state.
        // (YourPodsProClient.uploadEpisodeActions drops non-"play" rows, so without
        // this explicit call the un-complete never reached the Pro server.)
        if let syncClient {
            // Seed the CAS baseline's `syncedCompleted` to the
            // PRE-action value now, at the tap — before the network round-trip below that
            // might lose this un-complete (the owed entry recorded above keeps it for the
            // next sync, which replays it at the tap's stamp; a profile that keeps no owed
            // entry has no retry channel). If it IS lost, the next CAS conflict's `resolveCompleted` then sees
            // `local.completed(false) != baseline.syncedCompleted(true)` and attributes the
            // flip to this device — the un-complete wins outright instead of a stale/absent
            // baseline OR-ing it back to `true`.
            playerManager?.playbackBaselines.seedCompleted(episodeUrl: audioUrl, preActionValue: wasPlayedBeforeThisAction)
            // Stamped at the tap, and sent through the player so this episode's playback
            // pushes wait for it — a push landing first makes the server ignore it.
            let uncomplete: @MainActor () async -> Void = { [weak self, logger] in
                do {
                    try await syncClient.uncompletePlayback(
                        podcastUrl: podcastUrl,
                        episodeUrl: audioUrl,
                        episodeGuid: episodeGuid,
                        clientUpdatedAt: unmarkedAt
                    )
                    self?.episodeActionSync.confirmLocalRelisten(guid: episodeGuid, audioUrl: audioUrl)
                    if let batch {
                        batch.settle(guid: episodeGuid, landed: true)
                    } else {
                        self?.episodeActionSync.clearPendingUncomplete(guid: episodeGuid, stamp: unmarkedAt)
                    }
                } catch {
                    logger.error("uncompletePlayback failed, it stays owed for the next sync: \(error.localizedDescription)")
                    batch?.settle(guid: episodeGuid, landed: false)
                }
            }
            if let playerManager {
                playerManager.sendRelistenWrite(episodeUrl: audioUrl, uncomplete)
            } else {
                Task { await uncomplete() }
            }
        }

        logger.info("Marked episode \(episodeGuid) as unplayed")
    }
    
    /// Mark ALL episodes for a podcast as played, with server sync.
    ///
    /// A thin wrapper over `markEpisodesAsPlayed` — the selection is "every
    /// episode this would actually change". Stale and already-played episodes
    /// are filtered out *here* rather than inside the loop so the undo record
    /// covers exactly the episodes the action touched: banking a prior state
    /// for an episode the action skipped would make undo restore something it
    /// never changed.
    func markAllEpisodesAsPlayed(for podcast: Podcast) {
        let targets = podcast.episodes.filter { !$0.isStale && !$0.isPlayed }
        markEpisodesAsPlayed(targets, for: podcast)
    }

    /// Mark a specific set of episodes as played, with server sync.
    ///
    /// Records an undo entry capturing each episode's prior state, so reversing
    /// it over a partly-listened show restores the real positions rather than
    /// zeroing everything.
    ///
    /// The plays reach the server through the same two durable queues the single-episode path uses (gap5-5): the action
    /// outbox (the position, batched 50 to a request) and the completion outbox (`completed: true`, one request per
    /// episode), both stamped with the moment of the tap. A flush and a drain start at once; whatever fails, whatever a
    /// 429 or an outage stops, or a suspension interrupts, stays queued for the next sync instead of being dropped. This
    /// used to be a fire-and-forget Task with `try?` over N+N/50 serial requests that logged success unconditionally.
    func markEpisodesAsPlayed(_ episodes: [Episode], for podcast: Podcast) {
        guard !episodes.isEmpty else { return }
        // The positions still waiting in the outbox (offline, a 429 pause, a paused profile): the finish below replaces those
        // entries under the same keys, so an undo that the server never learned about has to be able to put them back.
        let unsent = episodeActionSync.unsentPlayActions(forGuids: Set(episodes.map(\.guid)))
        let prior = bulkActions.capturePriorState(episodes).map { state -> BulkActionUndo.PriorState in
            guard let action = unsent[state.guid] else { return state }
            var annotated = state
            annotated.unsentPosition = action.position
            annotated.unsentTotal = action.total
            annotated.unsentTimestamp = action.timestamp
            return annotated
        }
        let tappedAt = Date()
        let now = Int(tappedAt.timeIntervalSince1970)
        var actions: [EpisodeAction] = []
        var completions: [PendingCompletion] = []
        var seededUrls: [String] = []
        var modified = false
        let queuesForUpload = recordsPlayStateForUpload
        // The completion outbox is drained for YourPods profiles only; gPodder's completion is the `play` action itself.
        let queuesCompletions = episodeActionSync.queuesCompletionsForUpload
        
        for episode in episodes {
            if !episode.isStale && !episode.isPlayed {
                // The playhead before completion overwrites it with the duration: the only observed position for a feed
                // that declares no duration (see `markEpisodeAsPlayed`).
                let observedPosition = episode.listenedSeconds
                episode.isPlayed = true
                if let total = episode.durationSeconds {
                    episode.listenedSeconds = total
                }
                modified = true
                handleDownloadCleanup(for: episode.guid, podcastUrl: podcast.url)
                
                // Same fallback as the single-episode markEpisodeAsPlayed above —
                // a feed with no <itunes:duration> leaves durationSeconds nil forever,
                // so `?? 0` here pushed positionSec: 0 to the server for a bulk mark-
                // played, erasing a real playhead. `observedPosition` is the last
                // observed position when the overwrite above did not run.
                let total = episode.durationSeconds ?? observedPosition
                let audioUrl = episode.audioUrl ?? ""
                actions.append(EpisodeAction(
                    podcast: podcast.url,
                    episode: audioUrl,
                    guid: episode.guid,
                    action: "play",
                    timestamp: now,
                    position: total,
                    started: 0,
                    total: total,
                    device: InstallIdentity.installId
                ))
                if queuesCompletions {
                    seededUrls.append(audioUrl)
                    completions.append(PendingCompletion(
                        podcastUrl: podcast.url,
                        episodeUrl: audioUrl,
                        episodeGuid: episode.guid,
                        durationSec: Double(total),
                        eventTime: tappedAt,
                        positionSec: episode.durationSeconds.map(Double.init) ?? Double(observedPosition),
                        title: episode.title, podcastTitle: podcast.title, artUrl: episode.imageUrl ?? podcast.logoUrl
                    ))
                }
            }
        }
        
        guard modified else { return }
        
        modelContext.safeSave()
        // A playlist add still pending for one of them would un-complete it on every device.
        playerManager?.noteEpisodesMarkedPlayed(Set(actions.compactMap(\.guid)))
        // Seed each baseline's `syncedCompleted` with the pre-action value, at the tap (a bulk mark
        // only touches unplayed episodes), in one write.
        if !seededUrls.isEmpty { playerManager?.playbackBaselines.seedCompleted(episodeUrls: seededUrls, preActionValue: false) }
        // Local-first: the action map records the plays, and the outbox queues them when there is somewhere to send them
        // (a live client, or a profile that is paused and will resume).
        episodeActionSync.enqueueOutboxActions(actions)
        episodeActionSync.enqueueCompletions(completions)
        episodeActionSync.forcePersistActionMap()
        bulkActions.record(.markPlayed, prior: prior, podcast: podcast)
        
        logger.info("Marked \(actions.count) episodes as played for \(podcast.title) (\(queuesForUpload ? "queued for the server" : "local only"))")
        
        // Start the delivery now rather than at the next sync. Both stop at the first systemic failure or while a 429's
        // Retry-After runs, and both leave what they did not send queued.
        guard queuesForUpload, syncClient != nil else { return }
        bulkPlayedUploadTask?.cancel()
        bulkPlayedUploadTask = Task { [weak self] in
            // Tracked, so backgrounding (`cancelActiveSync`) cancels it: what it did not send stays queued for the next sync.
            _ = try? await self?.withTrackedSync { [weak self] in
                guard let self else { return }
                await self.flushPendingEpisodeActions()
                guard !Task.isCancelled, let client = self.syncClient else { return }
                await self.drainCompletionOutbox(using: client, baselines: self.playerManager?.playbackBaselines)
            }
        }
    }
    
    /// Mark a specific set of episodes as unplayed, with server sync.
    ///
    /// The inverse affordance for multi-select. Routes each episode through the
    /// existing single-episode path rather than reimplementing it: that path
    /// already emits the gPodder `new` outbox row *and* the Pro
    /// `uncompletePlayback` call, and a bulk copy of it would be one more place
    /// for those two to drift apart. It records and clears the owed un-completes
    /// once for the whole selection, not once per episode (rvb-5).
    func markEpisodesAsUnplayed(_ episodes: [Episode], for podcast: Podcast) {
        guard !episodes.isEmpty else { return }
        let prior = bulkActions.capturePriorState(episodes)

        let unmarkedAt = Date()
        var targets: [(podcastUrl: String, episode: Episode)] = []
        for episode in episodes where episode.isPlayed {
            guard let podcastUrl = episode.podcastUrl else {
                logger.debug("Skipped un-playing \(episode.guid): no podcast URL")
                continue
            }
            targets.append((podcastUrl, episode))
        }
        // One write, durable before any request.
        var owed: [String: EpisodeActionSyncService.PendingUncomplete] = [:]
        for (podcastUrl, episode) in targets {
            guard let episodeUrl = episode.audioUrl, !episodeUrl.isEmpty else { continue }
            owed[episode.guid] = .init(podcastUrl: podcastUrl, episodeUrl: episodeUrl, stamp: unmarkedAt,
                                       restoredPosition: nil, restoredTotal: nil, restoredTimestamp: nil)
        }
        let batch = recordsOwedUncompletes ? episodeActionSync.beginUncompleteBatch(owed) : nil
        for (podcastUrl, episode) in targets {
            markEpisodeAsUnplayed(podcastUrl: podcastUrl, episodeGuid: episode.guid, unmarkedAt: unmarkedAt, batch: batch)
        }

        bulkActions.record(.markUnplayed, prior: prior, podcast: podcast)
        logger.info("Marked \(episodes.count) episodes as unplayed for \(podcast.title)")
    }

    // MARK: - gPodder Sync
    
    /// Pull subscription list from server and subscribe to any missing feeds.
    /// Also pushes any local-only subscriptions and pending removals to the server.
    /// Returns any URL rewrites from the server that need to be handled.
    ///
    /// ⚠️ Push-first invariant: pending removals are pushed BEFORE pulling server state.
    /// This prevents the "delete bounce-back" bug where a server pull re-adds a locally
    /// deleted subscription. Same pattern used for groups sync.
    func syncSubscriptions() async throws -> [URLRewriteConflict] {
        // Tracked so cancelActiveSync() (scenePhase .background) can stop
        // direct calls from view tasks (onboarding, profile activation, force
        // pull, vault promotion) that no lifecycle hook otherwise reaches.
        // Orchestrator callers keep their own cancellation: it propagates in.
        try await withTrackedSync { [weak self] in
            guard let self else { return [] }
            return try await self.syncSubscriptionsBody()
        }
    }

    /// Waits for the download manager's launch repair, which is what tells it which files exist, so a show the server
    /// removed has its downloads captured (`settleDownloads`) before its episode rows go. Returns false when the sync
    /// was cancelled meanwhile: nothing after this may write, and the next sync re-pulls the same window. A manager
    /// that failed to start, or none at all, does not hold the sync up.
    private func downloadsAreKnownBeforeRemoval() async -> Bool {
        try? await downloadManager?.waitUntilReady()
        guard !Task.isCancelled else {
            logger.info("syncSubscriptions cancelled while the download manager was starting — skipping apply and saves")
            return false
        }
        return true
    }

    private func syncSubscriptionsBody() async throws -> [URLRewriteConflict] {
        guard let client = syncClient else {
            logger.info("No sync client configured, skipping subscription sync")
            return []
        }

        let profileId = activeProfileId ?? "global"
        let since = UserDefaults.standard.integer(forKey: "lastSubscriptionSync_\(profileId)")
        logger.info("Syncing subscriptions since \(since)...")

        // ── Step 1: Push pending removals FIRST (push-first invariant) ──────────
        // If the user deleted podcasts since the last sync (including while offline),
        // push those removals before we pull, so the server reflects the deletion
        // before we merge its response into local state.
        //
        // ⚠️ We only clear a URL from pending removals after a CONFIRMED successful push.
        // If the push fails (network, token, server error), the URL stays in pending
        // and will be retried on the next sync.
        let pendingRemovals = pendingSubscriptionRemovals()
        var successfullyPushedRemovals: Set<String> = []
        if !pendingRemovals.isEmpty {
            let removalArray = Array(pendingRemovals)
            logger.info("Pushing \(removalArray.count) pending subscription removals before pull: \(removalArray)")
            do {
                _ = try await client.pushSubscriptions(add: [], remove: removalArray, deviceId: deviceId)
                successfullyPushedRemovals = pendingRemovals
                logger.info("Successfully pushed \(removalArray.count) subscription removal(s) to server")
            } catch {
                // Push failed — leave URLs in pendingRemovals so they retry next sync.
                // We still continue with the pull since the filteredAdditions guard will
                // prevent bounce-back for this sync cycle.
                logger.error("Failed to push pending subscription removals — will retry on next sync: \(error.localizedDescription)")
            }
        }


        // ── Step 2: Pull server state ─────────────────────────────────────────
        let delta = try await client.pullSubscriptionChanges(deviceId: deviceId, since: since)

        // Cancellation gate: cancellation lands during the await above. A
        // cancelled sync must not delete podcasts or open write transactions
        // on its way out — the timestamp is not advanced, so the next sync
        // re-pulls the same delta.
        guard !Task.isCancelled else {
            logger.info("syncSubscriptions cancelled after pull — skipping apply and saves")
            return []
        }

        // ── Step 3: Apply server removals ─────────────────────────────────────
        // Downloads of shows the server removed stay, as Not Subscribed.
        //
        // Every profile's library is a filter over ONE store, so a removal is split three ways: a pending local
        // re-add is skipped entirely (Step 5a pushes it, so it must survive), a show another saved profile holds leaves this
        // profile but keeps its row (the other profile still has the show, its episodes and its listening history), and only
        // the rest is deleted.
        var leavingThisProfile: [String] = []
        var toDelete: [String] = []
        if !delta.remove.isEmpty {
            guard await downloadsAreKnownBeforeRemoval() else { return [] }
            // A show the server removed is not retried: whatever kept it from arriving no longer matters.
            setPendingSubscriptionFetches(storedPendingFetches(forProfileId: profileId).subtracting(delta.remove),
                                          forProfileId: profileId)
            let pendingReAdds = pendingSubscriptionAdds()
            let heldElsewhere = subscriptionUrlsHeldByOtherProfiles(excluding: profileId)
            for removeUrl in delta.remove {
                if pendingReAdds.contains(removeUrl) {
                    logger.info("Server removal ignored: \(removeUrl) is a pending local re-add")
                } else if heldElsewhere.contains(removeUrl) {
                    logger.info("Server removal keeps the row: another profile holds \(removeUrl)")
                    leavingThisProfile.append(removeUrl)
                } else {
                    leavingThisProfile.append(removeUrl)
                    toDelete.append(removeUrl)
                }
            }
        }
        for removeUrl in leavingThisProfile {
            if let podcast = subscriptions.first(where: { $0.url == removeUrl }) {
                settleDownloads(of: podcast, disposition: .keep)
            }
        }
        // What this profile held before the removals below, read only when there are some.
        let heldBeforeRemoval = leavingThisProfile.isEmpty ? [] : subscriptionUrls(for: profileId)
        for removeUrl in leavingThisProfile {
            disassociateFromCurrentProfile(url: removeUrl)
        }
        // A completed pull removed these from this device's library: a removal event. A show this profile never held, and a
        // pending local re-add (never in `leavingThisProfile`), are not. Observation only.
        let leftLibrary = leavingThisProfile.filter { heldBeforeRemoval.contains($0) }
        if !leftLibrary.isEmpty { onSubscriptionsLeftLibrary?(leftLibrary, .serverRemoved) }
        if !toDelete.isEmpty {
            // A delete the store declined was rolled back: there is nothing new for the main context to read.
            let deleted = await syncStore.deletePodcasts(urls: toDelete)
            if deleted { reconcileAfterBackgroundWrites() }

            // Same rule as `removeSubscription`, for the path the server drives. The
            // episodes these validators vouched for have just been deleted, so each one
            // now describes content the store does not have. `deletePodcasts` does not
            // drop them itself, and this path calls neither local guard.
            await rssService.invalidateValidators(for: toDelete)
        }

        // ── Step 4: Apply server additions — but filter out locally-deleted URLs ─
        // If the server still returns a URL we locally deleted (it may not have
        // processed our push yet, or this is a delta window edge case), do NOT
        // re-add it. This is the bounce-back guard.
        let filteredAdditions = delta.add.filter { !pendingRemovals.contains($0) }
        if filteredAdditions.count < delta.add.count {
            let filtered = delta.add.count - filteredAdditions.count
            logger.info("Filtered \(filtered) bounce-back URL(s) from server add list (pending removal)")
        }

        
        // Shows an earlier sync's delta added that this device never stored come back here. A delta client does
        // not list them again and the cursor has moved past them, so the delta alone would lose them. A show the user
        // (pending removal) or the server (`delta.remove`) has since removed is not retried, and one this delta lists
        // again is already in `filteredAdditions`. A full list (Pro, or since == 0) is authoritative, so nothing is retried
        // from it: a pending show it still names is in `filteredAdditions`, and one it no longer names must not be fetched.
        let isFullList = await (client.returnsFullSubscriptionList) || since == 0
        let retriedUrls: [String] = isFullList ? [] : storedPendingFetches(forProfileId: profileId)
            .subtracting(pendingRemovals)
            .subtracting(delta.remove)
            .subtracting(filteredAdditions)
            .sorted()
        let candidateUrls = filteredAdditions + retriedUrls

        // Associate the filtered server URLs with profile (handles cross-profile scenarios)
        for feedUrl in candidateUrls {
            associateWithCurrentProfile(url: feedUrl)
        }

        // Filter to only truly new URLs that need fetching
        let newUrls = filterNewSubscriptionUrls(candidateUrls)
        logger.info("Subscription sync: \(filteredAdditions.count) from server (after bounce-back filter), \(retriedUrls.count) retried, \(newUrls.count) new to fetch")

        // Same rule as `addSubscription`, for the path the server drives: these URLs are
        // new to this device, so it holds no episodes for them and the fetch below must
        // be unconditional. A validator left by an earlier subscription, a preview in
        // search, a crash, a cancelled refresh or another profile would otherwise answer
        // 304 — and the 304 branch returns nil, which this path reads as "feed
        // unavailable" and skips. The podcast then never arrives, with nothing surfaced
        // to the user, and gPodder is a delta client so the URL never reappears in
        // `delta.add`. Recovery is a manual Force Pull, up to 30 days later.
        if !newUrls.isEmpty {
            await rssService.invalidateValidators(for: newUrls)
        }

        // Fetch and persist new feeds concurrently (batch of maxConcurrentFetches at a time)
        var addedCount = 0
        var insertedThisSync: Set<String> = []
        if !newUrls.isEmpty {
            subscriptionSyncProgress = (completed: 0, total: newUrls.count)

            for batchStart in stride(from: 0, to: newUrls.count, by: Self.maxConcurrentFetches) {
                let batchEnd = min(batchStart + Self.maxConcurrentFetches, newUrls.count)
                let batch = Array(newUrls[batchStart..<batchEnd])

                // Fetch RSS feeds concurrently via RSSService actor
                let results = await withTaskGroup(
                    of: (String, ParsedPodcast, [ParsedEpisode])?.self
                ) { group -> [(String, ParsedPodcast, [ParsedEpisode])] in
                    for feedUrl in batch {
                        group.addTask { [weak self] in
                            guard let self else { return nil }
                            do {
                                let result = try await self.rssService.fetchFeed(url: feedUrl)
                                guard let (parsed, episodes) = result else { return nil }
                                return (feedUrl, parsed, episodes)
                            } catch {
                                await MainActor.run {
                                    self.logger.error("Failed to fetch \(feedUrl): \(error.localizedDescription)")
                                }
                                return nil
                            }
                        }
                    }

                    var collected: [(String, ParsedPodcast, [ParsedEpisode])] = []
                    for await result in group {
                        if let result { collected.append(result) }
                    }
                    return collected
                }

                // Cancellation gate: cancellation lands during the batch fetch.
                // Skip persisting — these feeds are re-fetched next sync.
                if Task.isCancelled {
                    subscriptionSyncProgress = nil
                    logger.info("syncSubscriptions cancelled mid-fetch — skipping persist (\(addedCount) added so far)")
                    return []
                }

                // Build payloads on main (snapshot sortOrder before crossing to actor)
                let payloads = results.map { (feedUrl, parsed, episodes) in
                    NewPodcastPayload(
                        url: feedUrl,
                        parsed: parsed,
                        episodes: episodes,
                        sortOrder: subscriptions.count + addedCount
                    )
                }

                // Persist on background actor
                let insertedUrls = await syncStore.persistNewPodcasts(payloads)
                insertedThisSync.formUnion(insertedUrls)
                reconcileAfterBackgroundWrites()

                // Associate inserted URLs with profile + update progress (MainActor)
                for url in insertedUrls {
                    associateWithCurrentProfile(url: url)
                    addedCount += 1
                    subscriptionSyncProgress = (completed: addedCount, total: newUrls.count)
                    logger.info("Added subscription from server (\(addedCount)/\(newUrls.count)): \(url)")
                }
            }

            subscriptionSyncProgress = nil
        }

        // ── Step 5: Push pending adds, apply remote deletions, clear pending queues ─
        //
        // SERVER-AUTHORITATIVE MODEL:
        //   - Only push URLs the user explicitly added on this device (pendingAdds).
        //   - If a URL is local, NOT on server, and NOT a pending add → another device
        //     deleted it → remove it locally.
        //
        // This replaces the old "push all local-only URLs" approach which re-added
        // podcasts deleted from the web/server by treating them as pending adds.

        var allRewrites: [URLRewrite] = []
        let serverUrls = Set(filteredAdditions)
        let pendingAdds = pendingSubscriptionAdds()
        loadSubscriptions()

        // Remember what this sync was asked to store and did not, before the cursor moves past it below. A show another
        // profile already stored is skipped by the persist but is subscribed now, so it counts as stored. A sync cancelled
        // mid-fetch returned above and records nothing.
        let notStored = Set(newUrls).subtracting(insertedThisSync).subtracting(subscriptions.map(\.url))
        setPendingSubscriptionFetches(notStored, forProfileId: profileId)
        if !notStored.isEmpty {
            logger.info("⟦SUBS⟧ \(notStored.count) new show(s) not stored this sync — retried next sync")
        }

        // Step 5a: Push pending adds (only URLs this device explicitly added)
        let urlsToAdd = localSubscriptionsToUpload(serverUrls: serverUrls)  // now returns pendingAdds − serverUrls
        var successfullyPushedAdds: Set<String> = []
        if !urlsToAdd.isEmpty {
            logger.info("Pushing \(urlsToAdd.count) pending local add(s) to server: \(urlsToAdd)")
            do {
                let rewrites = try await client.pushSubscriptions(add: urlsToAdd, remove: [], deviceId: deviceId)
                successfullyPushedAdds = Set(urlsToAdd)
                allRewrites.append(contentsOf: rewrites)
                logger.info("Pushed \(urlsToAdd.count) pending add(s) to server")
            } catch {
                // Leave in pendingAdds — will retry next sync
                logger.error("Failed to push pending adds — will retry next sync: \(error.localizedDescription)")
            }
        }

        // Step 5b: Apply remote deletions
        // Safe when the server response represents the COMPLETE subscription list:
        //   - Full sync (since=0): delta.add is the full list for any client
        //   - Full-list clients (YourPods Pro): delta.add is ALWAYS the full list
        // During incremental syncs (since>0) for delta clients (gPodder), delta.add
        // only contains new additions — comparing against it would wipe the library.
        // Explicit server removals during incremental syncs are handled by Step 3.
        var remoteDeleteCount = 0
        if isFullList {
            let localUrls = Set(subscriptions.map(\.url))
            let remotelyDeleted = localUrls
                .subtracting(serverUrls)          // server doesn't have it
                .subtracting(pendingAdds)          // user didn't add it locally
                // …nor while step 5a's push was in flight: an import adds shows during that await, after the
                // snapshot above was taken.
                .subtracting(pendingSubscriptionAdds())
                .subtracting(pendingRemovals)      // not already mid-removal

            remoteDeleteCount = remotelyDeleted.count
            if !remotelyDeleted.isEmpty {
                guard await downloadsAreKnownBeforeRemoval() else { return [] }
                logger.info("Disassociating \(remotelyDeleted.count) remote deletion(s) from profile: \(remotelyDeleted)")
                for url in remotelyDeleted {
                    if let podcast = subscriptions.first(where: { $0.url == url }) {
                        settleDownloads(of: podcast, disposition: .keep)
                    }
                    disassociateFromCurrentProfile(url: url)
                    // Do NOT delete Podcast from SwiftData — it may belong to other
                    // profiles or be recoverable. Explicit deletions via delta.remove
                    // (Step 3) and user action are the only safe deletion paths.
                    logger.info("Disassociated from profile (deleted from another device): \(url)")
                }
            }
        } else {
            logger.debug("Skipping remote deletion check — incremental sync (since=\(since)); explicit removals handled in Step 3")
        }

        // Cancellation gate: Step 5a's push catch swallows CancellationError,
        // so cancellation during that await would otherwise reach this save.
        // Skipping the timestamp keeps the next sync re-pulling safely; an
        // already-confirmed push is idempotent to re-push.
        guard !Task.isCancelled else {
            logger.info("syncSubscriptions cancelled before final save — skipping (next sync re-pulls)")
            return []
        }

        UserDefaults.standard.set(delta.timestamp, forKey: "lastSubscriptionSync_\(profileId)")
        modelContext.safeSave()
        loadSubscriptions()

        // Step 5c: Clear confirmed pending queues
        //
        // A pending add the server already lists is confirmed as surely as a 201 would confirm it. Step 5a left it out
        // of the push (`pendingAdds − serverUrls`), so nothing else would ever clear it: it would block Step 5b's remote
        // deletion for good, and once the server dropped the show (a web unsubscribe) the next sync's 5a would push it
        // back and re-follow it. Compared as the exact strings 5a subtracts.
        let addsTheServerAlreadyLists = pendingAdds.intersection(serverUrls)
        for url in successfullyPushedAdds    { clearPendingSubscriptionAdd(url) }
        for url in addsTheServerAlreadyLists { clearPendingSubscriptionAdd(url) }
        for url in successfullyPushedRemovals { clearPendingSubscriptionRemoval(url) }
        if !successfullyPushedAdds.isEmpty {
            logger.info("Cleared \(successfullyPushedAdds.count) confirmed add(s) from pending set")
        }
        if !addsTheServerAlreadyLists.isEmpty {
            logger.info("Cleared \(addsTheServerAlreadyLists.count) pending add(s) the server already lists")
        }
        if !successfullyPushedRemovals.isEmpty {
            logger.info("Cleared \(successfullyPushedRemovals.count) confirmed removal(s) from pending set")
        }

        logger.info("Subscription sync complete: \(addedCount) added, \(delta.remove.count) server-removed, \(remoteDeleteCount) remote-deleted")

        // Convert URL rewrites to user-facing conflicts
        return allRewrites.map { rewrite in
            let podcast = subscriptions.first(where: { $0.url == rewrite.oldUrl })
            return URLRewriteConflict(
                oldUrl: rewrite.oldUrl,
                newUrl: rewrite.newUrl,
                podcastTitle: podcast?.title,
                artworkUrl: podcast?.logoUrl
            )
        }
    }

    // MARK: - Episode Action Sync (forwarded to EpisodeActionSyncService)
    
    func syncEpisodeActions(force: Bool = true, strategy: SyncStrategy = .serverWins,
                            lookbackSeconds: Int = 0) async throws -> [SyncConflict] {
        // Tracked for the same reason as syncSubscriptions — see comment there.
        try await withTrackedSync { [weak self] in
            guard let self else { return [] }
            return try await self.episodeActionSync.syncEpisodeActions(
                force: force, strategy: strategy, lookbackSeconds: lookbackSeconds)
        }
    }
    
    @discardableResult
    func applyEpisodeActions(strategy: SyncStrategy = .serverWins) -> [SyncConflict] {
        episodeActionSync.applyEpisodeActions(strategy: strategy)
    }
    
    func applyEpisodeActionsAsync(strategy: SyncStrategy = .serverWins) async -> [SyncConflict] {
        await episodeActionSync.applyEpisodeActionsAsync(strategy: strategy)
    }
    
    func applyEpisodeActionsWithStatsAsync(strategy: SyncStrategy = .serverWins) async -> ([SyncConflict], Int) {
        await episodeActionSync.applyEpisodeActionsWithStatsAsync(strategy: strategy)
    }
    
    func applyEpisodeActionsWithStats(strategy: SyncStrategy = .serverWins) -> ([SyncConflict], Int) {
        episodeActionSync.applyEpisodeActionsWithStats(strategy: strategy)
    }
    
    func applyEpisodeActionsCore(strategy: SyncStrategy, cooperative: Bool) async -> ([SyncConflict], Int) {
        await episodeActionSync.applyEpisodeActionsCore(strategy: strategy, cooperative: cooperative)
    }
    
    func sendEpisodeAction(_ action: EpisodeAction) async {
        await episodeActionSync.sendEpisodeAction(action)
    }

    /// Queue an episode action in the outbox without pushing to the server.
    /// The action is stored in the outbox for deferred server push
    /// on the next foreground sync cycle. Used by `forceSyncProgress()`
    /// to avoid spawning async Tasks during app backgrounding (0xDEAD10CC fix).
    func queueEpisodeAction(_ action: EpisodeAction) {
        episodeActionSync.enqueueOutboxAction(action)
    }

    /// Records that the user chose to hear a played episode again — a `play` at position 0,
    /// started 0, total 0 — and uploads it. gPodder, Nextcloud and gpodder.net only.
    ///
    /// Without it, the old finish stays the newest play-state action: the next whole-map
    /// apply re-marks the episode played and the Up Next prune removes it.
    /// - Not `new`: Nextcloud ≥3.13.3 answers a `new` upload 200 and discards it. It keeps
    ///   one `play` row per episode, so this row replaces the finish there too.
    /// - `total` 0: Kasts marks a `play` played when `total > 0` and its own duration is
    ///   unknown; 0 takes its reset-position branch. mygpo wants `started` and `total`
    ///   together, so both are sent.
    /// - Stamped past any row already on record, so a finish pulled in the same second
    ///   can't win the pull merge's `>=` tie against it.
    func recordRelistenMarker(podcastUrl: String, guid: String, audioUrl: String) {
        guard episodeActionSync.infersCompletionFromActionHistory else { return }
        let newest = episodeActionSync.newestPlayStateAction(guid: guid, audioUrl: audioUrl)?.timestamp ?? 0
        let marker = EpisodeAction(
            podcast: podcastUrl,
            episode: audioUrl,
            guid: guid,
            action: "play",
            timestamp: max(Int(Date().timeIntervalSince1970), newest + 1),
            position: 0,
            started: 0,
            total: 0,
            device: InstallIdentity.installId
        )
        queueEpisodeAction(marker)
        logger.info("Recorded relisten marker for \(guid, privacy: .public)")
        Task { await flushPendingEpisodeActions() }
    }

    /// For surfaces that insert a `QueueItem` directly (search preview, shared link): adding
    /// an episode that is played here is a relisten, the same as `PlayerManager.addToQueue`'s
    /// re-add. No-op off gPodder, and for an item with no played row.
    func recordQueueRelistenIfPlayed(_ item: QueueItem) {
        guard episodeActionSync.infersCompletionFromActionHistory, !item.podcastUrl.isEmpty,
              playedStatus(forGuids: [item.id])[item.id] == true else { return }
        markEpisodeAsUnplayedLocally(podcastUrl: item.podcastUrl, episodeGuid: item.id)
        recordRelistenMarker(podcastUrl: item.podcastUrl, guid: item.id, audioUrl: item.audioUrl)
    }

    /// Enqueue a `completed: true` push for the given episode into the durable
    /// completion outbox. Replaces fire-and-forget Tasks in call sites so App Check 403 /
    /// network failures / background cancellation are retried on the next sync cycle.
    func enqueueCompletion(_ pending: PendingCompletion) {
        episodeActionSync.enqueueCompletion(pending)
    }

    /// Returns the set of episode GUIDs (or URLs) waiting in the completion outbox.
    /// Used by the orchestrator's apply step to skip un-completing an episode
    /// that we are about to re-push as completed.
    func pendingCompletionGuids() -> Set<String> {
        episodeActionSync.pendingCompletionGuids()
    }

    /// Drain the completion outbox, pushing each entry as `completed: true`.
    /// Called by the orchestrator early in each sync cycle (before the apply step).
    ///
    /// `baselines` is the caller's `PlaybackBaselineStore` — `PlayerManager` owns the only
    /// instance, and it is threaded in rather than looked up because two stores over one
    /// file would each hold their own dictionary and the last `persist()` would win. Pass
    /// `nil` only where there is genuinely no CAS baseline to keep (gPodder, tests that
    /// assert on the push rather than the answer); a nil here silently opts the episode
    /// out of the compare-and-set on its next push.
    func drainCompletionOutbox(using client: any SyncClient, baselines: PlaybackBaselineStore?) async {
        await episodeActionSync.drainCompletionOutbox(using: client, baselines: baselines)
    }

    /// Retry any pending hidden/favorite pushes — mirrors `drainCompletionOutbox`
    /// above and `syncSubscriptionsBody`'s push-first handling of
    /// `pendingSubscriptionRemovals`. Called by the orchestrator each sync cycle,
    /// before the same window's `applyHiddenChanges`/`applyFavoriteChanges`.
    func drainPendingHiddenAndFavoritePushes(using client: any SyncClient) async {
        await episodeActionSync.drainPendingHiddenAndFavoritePushes(using: client)
    }

    func getLatestAction(for guid: String) -> EpisodeAction? {
        episodeActionSync.getLatestAction(for: guid)
    }
    
    // MARK: - Conflict Resolution (forwarded)
    
    /// A conflict this device detected (no server row) — the explicit-position shape.
    @discardableResult
    func resolveConflict(_ conflict: SyncConflict, chosenPosition: Int) async -> ConflictResolveOutcome {
        await episodeActionSync.resolveConflict(conflict, chosenPosition: chosenPosition)
    }

    /// A conflict the server recorded — names a side and applies only what the server
    /// reports it holds afterwards.
    func resolveRecordedConflict(_ conflict: SyncConflict, side: ConflictSide) async -> RecordedConflictResolveOutcome {
        await episodeActionSync.resolveRecordedConflict(conflict, side: side)
    }

    /// Re-read the conflict list the sheet is showing, after the server has told us the
    /// row we answered is out of date (`409 conflict_stale`).
    ///
    /// Not a sync step and deliberately not `refreshAndSync`: nothing is applied, no
    /// cursor moves, no local state changes. It re-reads one list so the sheet stops
    /// showing rows the server has already pruned. Returns `nil` when the list could not
    /// be re-read at all, which the caller must not confuse with "there are none".
    func refreshServerConflicts() async -> [SyncConflict]? {
        guard let proClient = syncClient as? YourPodsProClient else { return nil }
        do {
            let response = try await proClient.getSyncConflicts()
            return ProSyncOrchestrator.mergedServerPositionConflicts(
                local: [], server: response.conflicts
            )
        } catch {
            logger.error("Could not refresh conflicts after a stale resolution: \(error.localizedDescription)")
            return nil
        }
    }
    
    // MARK: - URL Rewrite Resolution
    
    /// Accept a server URL rewrite — update the local podcast's feed URL.
    /// Accept a server feed-URL rewrite. Returns whether it actually landed.
    ///
    /// **Server first, local rename second.** The previous order — rename locally, then fire
    /// a `Task` that only logged its failure — is what left the library and the server
    /// permanently disagreeing about a feed's URL with no way to retry: the prompt was gone,
    /// the local URL had moved, and nothing recorded that the server never agreed. Web has
    /// always held the prompt until success, which is why the server's new 500 hands it a
    /// working retry for free.
    ///
    /// A `false` return means the caller must keep the prompt pending.
    @discardableResult
    func acceptUrlRewrite(_ rewrite: URLRewriteConflict) async -> Bool {
        let profileAtStart = activeProfileId
        guard subscriptions.contains(where: { $0.url == rewrite.oldUrl }) else {
            logger.warning("Cannot apply URL rewrite: no podcast found for \(rewrite.oldUrl)")
            return false
        }

        if let client = syncClient {
            do {
                let response = try await client.resolveUrlRewrite(
                    oldUrl: rewrite.oldUrl,
                    newUrl: rewrite.newUrl,
                    accept: true
                )
                // `0` is a successful rename that matched nothing — worth seeing, since it
                // means the server and this device disagreed about what was subscribed.
                logger.info("Resolved URL rewrite on server: \(response.updated.map(String.init) ?? "unknown") row(s) moved")
            } catch {
                logger.error("URL rewrite rejected by server, leaving the library unchanged: \(error.localizedDescription)")
                return false
            }
        }

        // Re-resolve after the await: the subscription list can change while the request is
        // in flight, and renaming a podcast that is no longer there would be a silent write
        // against stale state.
        guard activeProfileId == profileAtStart,
              let podcast = subscriptions.first(where: { $0.url == rewrite.oldUrl }) else {
            logger.warning("URL rewrite resolved on the server but the podcast is no longer in the active profile")
            return false
        }

        let oldUrl = podcast.url
        podcast.url = rewrite.newUrl
        guard modelContext.safeSave() else {
            podcast.url = oldUrl
            logger.error("URL rewrite resolved on the server but the local rename couldn't be saved")
            return false
        }
        migrateSubscriptionURL(from: oldUrl, to: rewrite.newUrl)
        loadSubscriptions()

        // The episodes this validator vouched for moved to the new URL.
        await rssService.invalidateValidators(for: [oldUrl])

        // NOTE: there is deliberately no second server push here. The single
        // `accept: true` call happens above, BEFORE the local rename, and this
        // function returns early on its failure. That ordering is load-bearing:
        // the account's subscription list is authoritative for a full-list client,
        // so a rename committed locally against a push that never landed would be
        // undone by the next syncSubscriptions (oldUrl re-added, newUrl
        // disassociated) and the unresolved conflict would re-prompt.
        logger.info("Accepted URL rewrite: \(oldUrl) → \(rewrite.newUrl)")
        return true
    }

    /// Reject a server URL rewrite — keep the local URL unchanged. Returns whether the
    /// rejection was recorded server-side; a `false` return means the caller should keep the
    /// prompt so the user's decision isn't silently lost.
    @discardableResult
    func rejectUrlRewrite(_ rewrite: URLRewriteConflict) async -> Bool {
        // Local session suppression happens either way — the sheet must not re-pop at the
        // user mid-session even if the server call fails.
        playerManager?.recordRejectedUrlRewrite(oldUrl: rewrite.oldUrl)

        guard let client = syncClient else {
            logger.info("Rejected URL rewrite for \(rewrite.oldUrl) → \(rewrite.newUrl). Keeping local URL.")
            return true
        }

        do {
            // Durable rejection (needs a current server): without it the bridge re-detects the same
            // pair and re-prompts every sync cycle, so "no" only ever meant "not right now".
            _ = try await client.resolveUrlRewrite(
                oldUrl: rewrite.oldUrl,
                newUrl: rewrite.newUrl,
                accept: false
            )
            logger.info("Rejected URL rewrite for \(rewrite.oldUrl) → \(rewrite.newUrl). Keeping local URL.")
            return true
        } catch {
            logger.error("Failed to record URL rewrite rejection: \(error.localizedDescription)")
            return false
        }
    }
    
    // MARK: - Action Map Persistence (forwarded)
    
    func loadActionMap() {
        episodeActionSync.loadActionMap()
    }

    /// Restore the hidden-episode set persisted by the last run.
    ///
    /// Hidden-ness lives only in this set now that hiding no longer writes
    /// `Episode.isPlayed`, so without this call a hide lasts until the app quits.
    func loadHiddenGuids() {
        episodeActionSync.loadHiddenGuids()
    }

    func loadFavoriteGuids() {
        episodeActionSync.loadFavoriteGuids()
    }
    
    func loadConflictCounts() {
        episodeActionSync.loadConflictCounts()
    }
    
    func loadOutbox() {
        episodeActionSync.loadOutbox()
        episodeActionSync.loadCompletionOutbox()
    }
    
    /// Flush all pending outbox entries to the server.
    /// Call on app resume, pause, and background transitions.
    func flushPendingEpisodeActions() async {
        await episodeActionSync.flushOutbox()
    }
    
    // MARK: - Profile Cleanup
    
    /// Remove all UserDefaults data associated with a profile.
    /// Call this before or after removing the profile from the profiles list.
    ///
    /// The profile's translation records are released on a task this returns (nil without a translation library): what the server
    /// holds is forgotten and what it never took stays as local records. `keepingPushedTranslations` is for an account
    /// deletion alone, where the server holds nothing any more, so every record stays.
    @discardableResult
    func clearProfileData(profileId: String, keepingPushedTranslations: Bool = false) -> Task<Void, Never>? {
        #if os(macOS)
        onMacAgentProfileRemoval?(profileId)
        #endif
        let defaults = UserDefaults.standard
        defaults.removeObject(forKey: "subscriptionUrls_\(profileId)")
        defaults.removeObject(forKey: "lastSubscriptionSync_\(profileId)")
        defaults.removeObject(forKey: "lastEpisodeActionSync_\(profileId)")
        defaults.removeObject(forKey: "pendingSubscriptionAdds_\(profileId)")
        defaults.removeObject(forKey: "pendingSubscriptionRemovals_\(profileId)")
        defaults.removeObject(forKey: pendingFetchesKey(forProfileId: profileId))
        // Which folder each show was in on the server, per wire profile, and the intent to empty it.
        // And which groups its reads of each wire profile's list held.
        let assignmentBasePrefix = Self.groupAssignmentsBasePrefix(profileId: profileId)
        let groupsSeenPrefix = Self.groupsSeenPrefix(profileId: profileId)
        for key in defaults.dictionaryRepresentation().keys
        where key.hasPrefix(assignmentBasePrefix) || key.hasPrefix(groupsSeenPrefix) {
            defaults.removeObject(forKey: key)
        }
        defaults.removeObject(forKey: Self.groupAssignmentsDeliberatelyEmptiedKey(profileId: profileId))
        defaults.removeObject(forKey: Self.groupAssignmentsDeletedGroupsKey(profileId: profileId))
        defaults.removeObject(forKey: Self.automaticGroupAssignmentsKey(profileId: profileId))
        defaults.removeObject(forKey: Self.automaticGroupFoldersKey(profileId: profileId))
        // The groups base, version and pull mark this profile wrote: a profile later made for the same account reads first.
        removeGroupsStateOwned(byProfileId: profileId)
        // The per-podcast settings delta cursor, per wire profile. A profile later recreated with the same id would
        // otherwise pull a delta against a server document it has never applied.
        removePodcastSettingsCursors(profileId: profileId)
        // What this device uploaded to *that* profile's Nextcloud server says nothing
        // about any other, and the profile is going away. Left behind, a profile later
        // recreated with the same id inherits the digests and skips uploading notes the
        // new server has never seen.
        defaults.removeObject(forKey: NotesUploadLedger.defaultsKey(profileId: profileId))
        // The episodes whose notes this profile's server refused for the account's episode limit. With the profile
        // gone nothing would release them. The park is one blob for every profile: this edits it, other profiles' stay.
        annotationService.limitParking.releaseAll(profileId: profileId)
        // The profile's Up Next removal hold-out: with the profile gone nothing loads that key again, so nothing would age it out.
        QueueRemovalHoldout.clear(owner: profileId, from: defaults)
        episodeActionSync.removeOutboxEntries(forProfileId: profileId)
        episodeActionSync.removePendingPushes(forProfileId: profileId)
        // Delete the profile's scoped action map + completion outbox so its positions
        // can't leak into another profile's sync (and onward to that profile's server).
        episodeActionSync.deleteProfileFiles(forProfileId: profileId)
        // The stops this profile still owed its server: tagged with their owner, so never replayed to another profile, but with
        // the profile gone no drain would ever retire them. Every profile's stops share one file (`PlaybackBaselineStore
        // .stopsFileName`), which the player's store holds whichever profile it was built for: only this profile's leave it.
        playerManager?.playbackBaselines.removeStops(owner: profileId)
        // The translations delta cursor, per profile. A profile recreated with the same id would otherwise skip the records its
        // cursor passed. What this profile never pushed stays as local records, and after an account deletion everything does.
        defaults.removeObject(forKey: SettingsManager.translationsCursorKey(profileId: profileId))
        // The notes delta cursor, per profile. A profile recreated with the same id would otherwise pull a delta against an
        // account whose notes it has never applied.
        defaults.removeObject(forKey: SettingsManager.annotationsCursorKey(profileId: profileId))
        // Whether this profile's account stores `syncConflictStrategy`. A profile recreated with the same id is a
        // new binding, and stores it once more if its account leaves it unset.
        defaults.removeObject(forKey: SettingsManager.conflictStrategyStoredKey(profileId: profileId))
        defaults.removeObject(forKey: SettingsManager.conflictStrategyStoredAccountKey(profileId: profileId))
        let translationCleanup = translations.map { library in
            Task { _ = await library.releaseAll(boundTo: profileId, keepingPushed: keepingPushedTranslations) }
        }
        logger.info("Cleared data for profile \(profileId)")
        return translationCleanup
    }

    /// Swap the episode-action state (action map, completion outbox) to another profile.
    /// Call when activating a profile so a switch does not carry the previous profile's
    /// positions into the newly active one.
    func switchActiveProfile(to profileId: String?) {
        // The listening-stats cache is one global entry (show titles, artwork, daily listening): the next profile must
        // not show or speak the previous one's. The same no-op test `switchProfile` applies to itself.
        if episodeActionSync.effectiveProfileId != (profileId ?? "global") {
            ListeningStatsService.clearCache()
            logger.info("Cleared the listening-stats cache: the active profile changed")
        }
        episodeActionSync.switchProfile(to: profileId)
    }

    /// The active profile was removed and no remaining profile can be activated: run as Vault.
    /// Clears the active profile id, swaps the episode-action state to the profile-less scope so nothing is written
    /// to the removed profile's files, and unwires the client (a Vault library must not keep syncing against the
    /// server whose profile was just removed).
    func runAsVaultAfterActiveProfileRemoval(settings: SettingsManager) async throws {
        try await withDiscoveryBindingPublication(profile: nil, activeProfileID: nil, client: nil) {
            settings.activeProfileId = nil
            switchActiveProfile(to: nil)
            setSyncClient(nil, deviceId: "local")
            loadSubscriptions()
        }
    }
    
    /// Check whether other profiles exist (to distinguish migration from fresh profile).
    static func hasOtherProfiles(excluding profileId: String) -> Bool {
        guard let data = UserDefaults.standard.data(forKey: "serverProfiles") else {
            return false
        }
        return ServerProfile.decodeSavedList(data).contains { $0.id != profileId }
    }
    
    // MARK: - Action Map Pruning

    
    /// Maximum age (in seconds) for action map entries from unsubscribed podcasts.
    /// Entries for *subscribed* podcasts are always kept regardless of age.
    private static let pruneMaxAge: TimeInterval = 90 * 86400 // 90 days
    
    /// Prune stale entries from the action map.
    ///
    /// Removes entries where:
    /// - The podcast is NOT in the current subscriptions, AND
    /// - The action timestamp is older than `pruneMaxAge` (90 days).
    ///
    /// Entries for subscribed podcasts are always kept (even if old) because
    /// they may still be needed for sync conflict detection.
    func pruneActionMap() {
        let subscribedUrls = Set(subscriptions.map(\.url))
        let cutoff = Int(Date().timeIntervalSince1970) - Int(Self.pruneMaxAge)
        
        var pruned = actionMap
        var removeCount = 0
        for (guid, action) in pruned {
            // Keep if the podcast is still subscribed
            if subscribedUrls.contains(action.podcast) { continue }
            // Remove if older than 90 days AND unsubscribed
            if action.timestamp < cutoff {
                pruned.removeValue(forKey: guid)
                removeCount += 1
            }
        }
        
        if removeCount > 0 {
            episodeActionSync.replaceActionMap(pruned)
            logger.info("Pruned \(removeCount) stale action map entries (unsubscribed, >90d)")
        }
    }
    
    // MARK: - Crash-Safe Batch Uploads
    
    /// Buffer an episode action for later batch upload.
    /// Replaced by the outbox system — forwards to `queueEpisodeAction`.
    func bufferEpisodeAction(_ action: EpisodeAction) {
        queueEpisodeAction(action)
    }
    
    /// Flush all pending buffered actions to the server.
    /// Replaced by the outbox system — forwards to `flushPendingEpisodeActions`.
    func flushPendingActions() async {
        await flushPendingEpisodeActions()
    }
}
