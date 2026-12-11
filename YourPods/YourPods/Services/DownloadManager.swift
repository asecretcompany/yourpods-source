import Foundation
import os
import CryptoKit

/// Manages episode downloads for offline listening.
///
/// Uses `URLSession` background downloads so downloads survive app backgrounding.
///
/// **Limitation: Password-protected feeds**
/// `URLSessionConfiguration.background` does not support custom request headers
/// (like `Authorization`) set at the task level. For protected feeds, downloads
/// fall back to a foreground `URLSession.shared` session, which — unlike the
/// background session public feeds use — does not survive app termination on
/// its own. To close that gap without ever writing the credential to disk,
/// `downloadEpisode` records a pending-download entry (guid + feed URL only)
/// before it starts, and `resumePendingProtectedDownloads()` re-triggers it at
/// the next launch by looking the `Authorization` header up again through
/// `authHeaderResolver`. If that lookup comes back empty (e.g. the Keychain
/// isn't unlocked yet after a reboot), the entry is left pending for a later
/// launch rather than surfaced as a failure.
@Observable
@MainActor
final class DownloadManager: NSObject {
    private let logger = Logger(subsystem: "com.yourpods", category: "DownloadManager")
    
    var activeDownloads: [String: DownloadTask] = [:] {  // episodeGuid → task
        didSet {
            let guids = Set(activeDownloads.keys)
            if guids != inFlightGuids { inFlightGuids = guids }
        }
    }
    /// The GUIDs in `activeDownloads`. Assigned only when membership changes, so a view that
    /// needs to know "is anything downloading?" isn't redrawn on every progress tick.
    private(set) var inFlightGuids: Set<String> = []
    /// Moves when a write reaches `transferHandles`, `backgroundTasks` or `pausingGuids`: the inputs of `canPause`
    /// that are kept out of observation, so that a view reading `canPause` is redrawn when they change (a
    /// background task registers a turn after its row appears, with no progress tick to redraw it). Bumped on every
    /// write to those three, which happen a handful of times per download and never per progress tick.
    private(set) var transferStateRevision: UInt64 = 0
    /// True once the record backfill has run (`backfillRecords`), even if it found nothing to do. Until then a
    /// download that has an episode but no record yet looks like an unknown file.
    private(set) var recordsBackfilled = false
    var downloadedFiles: [String: URL] = [:]  // episodeGuid → local file URL
    
    let sourceMetadataStore: DownloadSourceMetadataStore
    private let directoryOverride: URL?
    private static let sharedSourceMetadataStore = DownloadSourceMetadataStore(directory:
        FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Downloads", isDirectory: true))
    @ObservationIgnored private var initializationTask: Task<Void, Error>?
    @ObservationIgnored private var readinessCallbacks: [@MainActor (DownloadManager) -> Void] = []
    private var initializationInProgress = false
    /// Waits before each automatic retry of a failed initialization, in order; when they run out the manager stops
    /// retrying on its own, and a wait for readiness or the next foreground starts a fresh attempt.
    @ObservationIgnored var initializationRetryDelays: [Duration] = [.seconds(2), .seconds(10), .seconds(30), .seconds(60), .seconds(120)]
    /// How the manager waits between retries. A test seam: tests must not sleep.
    @ObservationIgnored var sleepBeforeRetry: @MainActor (Duration) async -> Void = { try? await Task.sleep(for: $0) }
    @ObservationIgnored private var initializationFailures = 0
    @ObservationIgnored private var initializationRetryTask: Task<Void, Never>?
    private(set) var isReady = false
    private(set) var initializationFailure: String?
    private(set) var initializationRevision: UInt64 = 0
    /// Advances when a download's audio and provenance have both settled.
    /// Readers and local-transcript tooling can observe one atomic source boundary.
    private(set) var settledDownloadRevision: UInt64 = 0
    private(set) var settledSourceRevision: UInt64 = 0
    /// Only successfully published, verified transactions emit this bounded event.
    @ObservationIgnored var onVerifiedDownloadCompleted: (@MainActor (VerifiedDownloadCompletion) -> Void)?
    /// Called when a download lands for an episode that was played while it was still in flight
    /// (`notePlayedBeforeLanding(guid:)`), with its GUID and show URL (empty when nothing knew it). The file is on disk
    /// and published when this runs. The app applies the cleanup policy there (`PodcastManager`).
    @ObservationIgnored var onPlayedEpisodeLanded: (@MainActor (_ guid: String, _ podcastUrl: String) -> Void)?
    /// Called before any download start, cancel, delete or commit changes a source file. `guid` names the episode
    /// the mutation concerns; nil means the scope is unknown (store initialization), so a caller must assume
    /// every source may change. Lets the player withdraw only the local path that can actually change, instead of
    /// ending live captions on the playing episode because an unrelated one was downloaded.
    @ObservationIgnored var onSourceMutationWillBegin: (@MainActor (_ guid: String?) -> Void)?
    /// Notification after the existing source-operation tail releases ownership, including rollback.
    @ObservationIgnored var onSourceMutationDidSettle: (@MainActor () -> Void)?
    /// Derived from the existing owners; readers cannot verify during repair or a queued mutation.
    var sourcesAreSettled: Bool { isReady && !initializationInProgress && mutationTokens.isEmpty }
    @ObservationIgnored private var ownedTasks: [UUID: Task<Void, Never>] = [:]
    @ObservationIgnored private var transferTokens: [String: UUID] = [:]
    @ObservationIgnored private var completedTransfers: [String: CompletedDownloadRecoveryRecord] = [:]
    @ObservationIgnored private var acceptedRequestReceipts: [String: DownloadRequestReceipt] = [:]
    /// Counts only in-flight terminal decisions; each owner removes its entry on exit, including failure.
    @ObservationIgnored private var acceptedTerminalOperations: [UUID: Int] = [:]
    @ObservationIgnored private var retiredTransferGuids: Set<String> = []
    // A later durable acceptance authorizes only its own UUID, never captured older work.
    @ObservationIgnored private var postRetirementTransfers: [String: UUID] = [:]

    private func isLocallyRetired(guid: String, transferID: UUID?) -> Bool {
        guard retiredTransferGuids.contains(guid) else { return false }
        guard let transferID else { return true }
        return postRetirementTransfers[guid] != transferID
    }

    /// A transfer started again after a retire, once durably accepted, owns its own callbacks. Older
    /// UUIDs stay fenced: the retire mark is kept, and only this token is authorized past it.
    private func admitAfterRetirement(guid: String, token: UUID) {
        guard retiredTransferGuids.contains(guid) else { return }
        postRetirementTransfers[guid] = token
    }
    @ObservationIgnored private var transferHandles: [String: Task<Void, Never>] = [:] { didSet { transferStateRevision &+= 1 } }
    @ObservationIgnored private var backgroundTokens: [Int: UUID] = [:]
    @ObservationIgnored private var retiredBackgroundTasks: Set<Int> = []
    @ObservationIgnored private var mutationTails: [String: Task<Void, Never>] = [:]
    @ObservationIgnored private var mutationTokens: [String: UUID] = [:]
    private(set) var mutationFailures: [String: String] = [:]
    /// What each download is, keyed by episode GUID: the main-actor mirror of `_download_records.json`, which
    /// `DownloadSourceMetadataStore` owns and writes. It outlives an unsubscribe and
    /// a relaunch. A change shows here at once; the file follows on one ordered chain.
    private(set) var records: [String: DownloadRecord] = [:]
    /// The latest record write. Each new one awaits it, so writes reach the file in the order they were made.
    @ObservationIgnored private var recordWriteTail: Task<Void, Never>?
    /// GUIDs removed before the manager was ready: the disk copy loaded at readiness must not bring them back.
    @ObservationIgnored private var recordsRemovedBeforeReady: Set<String> = []
    private let fileManager = FileManager.default
    /// guid → the live background task's `DownloadTaskID` (the transport owns the task objects).
    @ObservationIgnored private var backgroundTasks: [String: Int] = [:] { didSet { transferStateRevision &+= 1 } }
    // Handshake state, per session identifier: each background session delivers its events, and has its
    // own finalizations in flight, independently of the other.
    @ObservationIgnored private var pendingFinalizations: [String: Int] = [:]
    /// Per session, whether the batch of events its completion handler belongs to has been delivered
    /// (`BackgroundEventLatch`). Starting or finishing a download is not a batch and never touches it.
    @ObservationIgnored private var eventLatches: [String: BackgroundEventLatch] = [:]
    /// The time, a test seam: the latch's early-delivery window is measured with it.
    @ObservationIgnored var clock: () -> Date = { Date() }
    /// Assigned in `init` once the background-session handshake has claimed its handlers; the placeholder is never used.
    @ObservationIgnored private var transport: DownloadTransport = UnstartedDownloadTransport()
    /// How a task's `taskDescription` is read. A test seam, so a test can count the decodes.
    @ObservationIgnored var decodeTaskDescription: (String) -> DownloadTaskSourceContext? = {
        try? DownloadTaskSourceContext.decodeTaskDescription($0)
    }
    /// The context decoded from each live task's description, by `DownloadTaskID`. A progress callback fires several
    /// times a second while an episode downloads, and decoding a JSON document on every one of them is work for
    /// the main queue that a once-per-task decode avoids. An entry is only reused while the task's description is
    /// the one it was decoded from, and goes when the task completes.
    @ObservationIgnored private var decodedTaskContexts: [Int: (description: String, context: DownloadTaskSourceContext)] = [:]
    /// GUIDs whose task has been retired and is being cancelled for resume data. `resume` waits for the data.
    @ObservationIgnored private var pausingGuids: Set<String> = [] { didSet { transferStateRevision &+= 1 } }
    /// The launch rehydration, so `waitForSettledOperations()` can wait for it.
    @ObservationIgnored private var rehydrationTask: Task<Void, Never>?
    /// True once launch rehydration has put the rows, tokens and records a request is decided against in place.
    @ObservationIgnored private var hasRehydrated = false
    /// Requests made before the manager was ready and rehydrated, decided in order when rehydration finishes.
    @ObservationIgnored private var heldRequests: [@MainActor (DownloadManager) -> Void] = []

    /// Completion handlers provided by the system when the app is woken for background download events,
    /// one per session. Each must be called after that session's delegate events have been delivered
    /// and its finalizations have settled.
    @ObservationIgnored private var backgroundSessionCompletionHandlers: [String: () -> Void] = [:]

    /// The any-network session's handler: the name `AppDelegate` and the handshake tests have always used.
    var backgroundSessionCompletionHandler: (() -> Void)? {
        get { backgroundSessionCompletionHandlers[Self.backgroundSessionIdentifier] }
        set { backgroundSessionCompletionHandlers[Self.backgroundSessionIdentifier] = newValue }
    }

    /// Live lookup for a protected feed's `Authorization` header, keyed by the
    /// podcast's feed URL. Defaults to the Keychain so a resumed download is
    /// authenticated without any extra wiring; tests override it so they never
    /// touch the real Keychain. Used by `resumePendingProtectedDownloads` and by
    /// `downloadEpisode`'s fallback when the caller has no header to give — the
    /// header itself is never persisted, only re-derived (see
    /// `PendingProtectedDownload`).
    @ObservationIgnored var authHeaderResolver: (String) -> String? = { podcastUrl in
        KeychainHelper.shared.buildBasicAuthHeader(forPodcastUrl: podcastUrl)
    }

    /// Automatic accepted requests stay dormant without explicit owner authorization.
    /// Admission only: slice 3 adds the captured generation/drain lease before binding publication.
    @ObservationIgnored var acceptedDownloadOriginIsAuthorized: @MainActor (DownloadDiscoveryOrigin) -> Bool = { _ in false }

    /// The device's network, for holding a protected-feed download that must wait for Wi-Fi.
    /// Set by `YourPodsApp` once the monitor exists (it is created after this manager).
    @ObservationIgnored var networkMonitor: NetworkMonitoring?

    /// Which platform's network rule applies. A test seam: the Mac never waits.
    @ObservationIgnored var platform: DevicePlatform = .current

    /// Whether the device is on an expensive network (cellular, hotspot) or offline.
    var isOnRestrictedNetwork: Bool {
        guard let networkMonitor else { return false }
        return networkMonitor.isExpensive || !networkMonitor.isConnected
    }

    /// Whether a download that may not use cellular has to wait right now. With no monitor yet the answer
    /// is "wait": launch calls `resumePendingProtectedDownloads()` before `YourPodsApp` creates the
    /// monitor, and the foreground call asks again once there is one. The Mac never waits.
    ///
    /// Known gap: `NetworkMonitor` reads Wi-Fi (not expensive, connected) until its first path update, and on a
    /// foreground it still holds its pre-suspension value until the queued update lands. In that window a held
    /// protected download can be released early, over cellular. The real fix is releasing on monitor updates,
    /// treating "no path yet" as held; that is follow-up work.
    private func mustWaitForWiFi(cellularAllowed: Bool?) -> Bool {
        guard cellularAllowed == false, platform != .macOS else { return false }
        return networkMonitor == nil || isOnRestrictedNetwork
    }

    /// The Mac has no cellular plan to protect in the app: every Mac download uses the any-network session,
    /// whatever a caller asks for.
    private func resolvedCellularAllowed(_ requested: Bool) -> Bool { requested || platform == .macOS }

    /// Performs a protected-feed (foreground) download. Injectable purely as a
    /// test seam: the two things that can go wrong on this path — which
    /// `Authorization` header the request actually carries, and what
    /// `handleDownloadCompleted` does with a non-2xx response — are both
    /// invisible from outside the manager otherwise, and a test that asserts
    /// them through a helper instead of through this call site cannot notice the
    /// call site changing.
    @ObservationIgnored var protectedDownloader: (URLRequest) async throws -> (URL, URLResponse) = { request in
        try await URLSession.shared.download(for: request)
    }

    /// Optional synchronization at the settled disk/live-map boundary, used by isolated I/O fixtures.
    /// This runs after the filesystem transaction returns, before ordered map publication.
    @ObservationIgnored var beforePublishingCommittedDownload: ((String, URL) async -> Void)?

    // MARK: - Background Session Handshake

    /// Identifier of the background `URLSession` that carries episode downloads.
    /// iOS quotes this back to the app delegate when it relaunches us to deliver
    /// download events, so the session and the delegate's comparison must never
    /// drift apart — both read this one constant.
    static let backgroundSessionIdentifier = "com.yourpods.downloads"

    /// Identifier of the Wi-Fi-only session. Same rule as above.
    static let wifiOnlySessionIdentifier = "com.yourpods.downloads.wifi"

    private static let ownedSessionIdentifiers: Set<String> = [backgroundSessionIdentifier, wifiOnlySessionIdentifier]

    /// The most recently created manager — the one whose `URLSession`s own the
    /// background downloads. `AppDelegate` is constructed by UIKit and cannot be
    /// injected into, so this registry is how the delegate reaches the live
    /// manager. Weak so a torn-down manager is never kept alive by it.
    ///
    /// Internal rather than private so tests can stage both launch orderings.
    static weak var current: DownloadManager?

    /// System completion handlers that arrived before any manager existed, by session identifier.
    /// See `handleBackgroundSessionEvents(identifier:completionHandler:)`.
    ///
    /// Internal rather than private so tests can stage both launch orderings.
    static var pendingBackgroundSessionCompletionHandlers: [String: () -> Void] = [:]

    /// The any-network session's parked handler: the name the handshake tests have always used.
    static var pendingBackgroundSessionCompletionHandler: (() -> Void)? {
        get { pendingBackgroundSessionCompletionHandlers[backgroundSessionIdentifier] }
        set { pendingBackgroundSessionCompletionHandlers[backgroundSessionIdentifier] = newValue }
    }

    /// The session identifier for a session kind.
    static func sessionIdentifier(for kind: DownloadSessionKind) -> String {
        switch kind {
        case .anyNetwork: backgroundSessionIdentifier
        case .wifiOnly: wifiOnlySessionIdentifier
        }
    }

    /// The session kind for a session identifier. A nil identifier (`URLSession.shared`, or the
    /// ephemeral sessions tests use) is the any-network session, and so is any identifier we don't own.
    static func sessionKind(forIdentifier identifier: String?) -> DownloadSessionKind {
        identifier == wifiOnlySessionIdentifier ? .wifiOnly : .anyNetwork
    }

    /// Route the system's background-session completion handler to something that
    /// will actually be able to call it.
    ///
    /// **The ordering here cannot be assumed.** On a background relaunch iOS may
    /// call the app delegate before `YourPodsApp.init()` has constructed a
    /// `DownloadManager`, in which case there is no live instance to hand the
    /// handler to. Rather than depend on a launch order Apple does not guarantee,
    /// a handler with nowhere to go is parked in
    /// `pendingBackgroundSessionCompletionHandlers` and claimed by the next
    /// `init()`. Whichever order the OS picks, the handler survives.
    static func handleBackgroundSessionEvents(identifier: String, completionHandler: @escaping () -> Void) {
        let logger = Logger(subsystem: "com.yourpods", category: "DownloadManager")

        guard ownedSessionIdentifiers.contains(identifier) else {
            // Not a session this app created, so there are no events of ours left
            // to deliver and we are already done. "Ignore" must never mean "never
            // call it" — an uncalled handler leaves the system holding a
            // background assertion, which is the same leak this fix exists to
            // close.
            logger.error("Background session events for unowned identifier \(identifier, privacy: .public) — completing immediately")
            completionHandler()
            return
        }

        if let manager = current {
            logger.info("Background session events handed to the live DownloadManager")
            manager.backgroundSessionCompletionHandlers[identifier] = chaining(
                manager.backgroundSessionCompletionHandlers[identifier], completionHandler)
            manager.eventLatches[identifier, default: BackgroundEventLatch()].handlerArrived(at: manager.clock())
            manager.drainBackgroundCompletionIfReady(forSessionIdentifier: identifier)
        } else {
            logger.info("Background session events arrived before any DownloadManager existed — parking the handler")
            pendingBackgroundSessionCompletionHandlers[identifier] = chaining(
                pendingBackgroundSessionCompletionHandlers[identifier], completionHandler)
        }
    }

    /// Compose rather than overwrite, so a second handler arriving before delivery
    /// cannot silently displace the first — dropping one is exactly the failure
    /// being fixed.
    private static func chaining(_ existing: (() -> Void)?, _ next: @escaping () -> Void) -> () -> Void {
        guard let existing else { return next }
        return { existing(); next() }
    }

    private var downloadsDirectory: URL {
        if let directoryOverride { return directoryOverride }
        let paths = fileManager.urls(for: .documentDirectory, in: .userDomainMask)
        return paths[0].appendingPathComponent("Downloads", isDirectory: true)
    }
    

    /// A protected-feed download that was in flight when persisted.
    /// Deliberately carries no credential — only enough to look the
    /// `Authorization` header up again via `authHeaderResolver` — because the
    /// header itself must never be written to disk.
    private struct PendingProtectedDownload: Codable, Equatable {
        let audioUrl: String
        let podcastUrl: String
        let privacyMode: Bool
        /// Whether the download may use cellular. Nil (a file written before this existed) means any network.
        var cellularAllowed: Bool? = nil
        var isUserRequestedReplacement: Bool = false
        private enum CodingKeys: String, CodingKey {
            case audioUrl, podcastUrl, privacyMode, cellularAllowed, isUserRequestedReplacement
        }
        init(audioUrl: String, podcastUrl: String, privacyMode: Bool, cellularAllowed: Bool? = nil,
             isUserRequestedReplacement: Bool = false) {
            self.audioUrl = audioUrl
            self.podcastUrl = podcastUrl
            self.privacyMode = privacyMode
            self.cellularAllowed = cellularAllowed
            self.isUserRequestedReplacement = isUserRequestedReplacement
        }
        init(from decoder: any Decoder) throws {
            let values = try decoder.container(keyedBy: CodingKeys.self)
            audioUrl = try values.decode(String.self, forKey: .audioUrl)
            podcastUrl = try values.decode(String.self, forKey: .podcastUrl)
            privacyMode = try values.decode(Bool.self, forKey: .privacyMode)
            cellularAllowed = try values.decodeIfPresent(Bool.self, forKey: .cellularAllowed)
            isUserRequestedReplacement = try values.decodeIfPresent(Bool.self, forKey: .isUserRequestedReplacement) ?? false
        }
    }

    /// Pending-download file, stored alongside the manifest.
    private var pendingProtectedDownloadsURL: URL {
        downloadsDirectory.appendingPathComponent("_pending.json")
    }

    /// In-memory pending set: episodeGuid → the info needed to resume it.
    private var pendingProtectedDownloads: [String: PendingProtectedDownload] = [:]

    override convenience init() {
        self.init(downloadsDirectory: nil)
    }

    /// Whether this process is an XCTest host: the app launched to run tests, or the test bundle itself.
    private static let isTestHost = NSClassFromString("XCTestCase") != nil

    /// Whether the transport's sessions are ephemeral rather than the app's two real background sessions
    /// (`com.yourpods.downloads`, `.wifi`).
    ///
    /// A manager with its own directory is a test's. A manager built in a test host with no directory is the app's
    /// own (`YourPodsApp`) or a test's `DownloadManager()`: it must not get real sessions either. A transfer started
    /// on a real background session outlives the process, and the next launch lists it in the Downloading section
    /// as a nameless "Episode" that never finishes (final review, sim-verify).
    static func usesEphemeralSessions(downloadsDirectory: URL?, isTestHost: Bool) -> Bool {
        downloadsDirectory != nil || isTestHost
    }

    init(downloadsDirectory: URL?, sourceMetadataStore: DownloadSourceMetadataStore? = nil,
         transport: DownloadTransport? = nil) {
        directoryOverride = downloadsDirectory
        let directory = downloadsDirectory ?? FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Downloads", isDirectory: true)
        self.sourceMetadataStore = sourceMetadataStore ?? (downloadsDirectory == nil
            ? Self.sharedSourceMetadataStore : DownloadSourceMetadataStore(directory: directory))
        super.init()
        try? DownloadsDirectory.createExcludedFromBackup(at: self.downloadsDirectory)

        // ── Background-download handshake ──
        // Register as the live manager, and claim any completion handlers the
        // system delivered before this instance existed (a background relaunch —
        // see handleBackgroundSessionEvents). Both happen BEFORE the background
        // sessions are recreated: recreating them is what starts delivery of the
        // queued events, and urlSessionDidFinishEvents firing against a nil
        // handler is precisely the dropped handshake this guards against.
        Self.current = self
        if !Self.pendingBackgroundSessionCompletionHandlers.isEmpty {
            backgroundSessionCompletionHandlers = Self.pendingBackgroundSessionCompletionHandlers
            Self.pendingBackgroundSessionCompletionHandlers = [:]
            logger.info("Claimed background-session completion handlers parked before this manager existed")
        }

        self.transport = transport ?? URLSessionDownloadTransport(
            delegate: self,
            ephemeral: Self.usesEphemeralSessions(downloadsDirectory: downloadsDirectory, isTestHost: Self.isTestHost))

        loadPlayedDates()
        loadPendingProtectedDownloads()
        // Rebuild the in-flight state once the records are loaded and launch repair has run.
        whenReady { manager in manager.rehydrationTask = Task { await manager.rehydrate() } }
        beginInitialization()
    }

    /// App-owned callbacks survive repair suspension and transient failure, independently of windows.
    /// Successful delivery is once per registration, after the complete playback map is published.
    func whenReady(_ callback: @escaping @MainActor (DownloadManager) -> Void) {
        if isReady { callback(self) }
        else { readinessCallbacks.append(callback) }
    }

    /// A failed operation can be retried without dropping bootstrap callbacks or starting duplicate scans.
    func retryInitialization() {
        guard !isReady, !initializationInProgress else { return }
        initializationRetryTask?.cancel()
        initializationRetryTask = nil
        beginInitialization()
    }

    /// Retries a failed initialization after the next backoff step, whatever the app is doing. A process that never
    /// becomes active (a background refresh, a CarPlay or Siri launch) has no foreground to retry from, and would
    /// otherwise keep its empty map, and an uninstalled offline resolver, for as long as it lives.
    private func scheduleInitializationRetry() {
        let attempt = initializationFailures
        initializationFailures += 1
        guard attempt < initializationRetryDelays.count else {
            logger.error("Download initialization is still failing; it will be tried again when something waits for it or the app is foregrounded")
            return
        }
        let delay = initializationRetryDelays[attempt]
        let wait = sleepBeforeRetry
        initializationRetryTask?.cancel()
        initializationRetryTask = Task { [weak self] in
            await wait(delay)
            guard let self, !Task.isCancelled else { return }
            self.initializationRetryTask = nil
            self.retryInitialization()
        }
    }

    private func beginInitialization() {
        onSourceMutationWillBegin?(nil)
        initializationInProgress = true
        initializationFailure = nil
        initializationRevision &+= 1
        initializationTask = Task {
            do {
                let files = try await self.sourceMetadataStore.initializeAndRepair()
                let completed = try await self.sourceMetadataStore.recoverableCompletedDownloads()
                // Display records: the disk copies, with anything set since launch winning. A failed read is an empty
                // disk copy, never a failed launch.
                let stored: [String: DownloadRecord]
                do { stored = try await self.sourceMetadataStore.records() }
                catch {
                    self.logger.error("Could not read download records at launch; starting with none: \(error.localizedDescription)")
                    stored = [:]
                }
                self.records = stored.merging(self.records) { _, pending in pending }
                for guid in self.recordsRemovedBeforeReady { self.records.removeValue(forKey: guid) }
                self.recordsRemovedBeforeReady.removeAll()
                self.downloadedFiles.merge(files) { current, _ in current }
                self.advanceSettledSourceRevision()
                self.isReady = true
                self.initializationInProgress = false
                self.initializationFailures = 0
                self.restoreCompletedTransfers(completed)
                self.onSourceMutationDidSettle?()
                let callbacks = self.readinessCallbacks
                self.readinessCallbacks.removeAll()
                for callback in callbacks { callback(self) }
            } catch {
                self.initializationInProgress = false
                self.initializationFailure = "Download initialization failed."
                self.onSourceMutationDidSettle?()
                let ns = error as NSError
                self.logger.error("Download initialization failed; retained startup actions can retry: \(String(describing: type(of: error)), privacy: .public) \(ns.domain, privacy: .public) \(ns.code, privacy: .public) — \(String(describing: error), privacy: .private)")
                if !(error is CancellationError) { self.scheduleInitializationRetry() }
                throw error
            }
        }
    }

    /// Startup repair is owned and awaited by all transfers and source mutations.
    func waitUntilReady() async throws {
        // A failure that has already happened is not the answer: whoever waits starts a fresh attempt. A caller that
        // joins an attempt still in flight sees that attempt's result.
        if !isReady, !initializationInProgress, initializationFailure != nil { retryInitialization() }
        try await initializationTask?.value
        try Task.checkCancellation()
    }

    /// Await the currently queued work, including cancellation rollback and chained deletions.
    func waitForSettledOperations() async {
        _ = try? await initializationTask?.value
        await rehydrationTask?.value
        while !ownedTasks.isEmpty {
            let tasks = Array(ownedTasks.values)
            for task in tasks { await task.value }
        }
    }

    /// Wait only for source ownership, leaving network transfers and their playback-independent work alone.
    func waitForSettledSources() async throws {
        try await waitUntilReady()
        while !mutationTails.isEmpty {
            try Task.checkCancellation()
            let tails = Array(mutationTails.values)
            for tail in tails { await tail.value }
        }
        try Task.checkCancellation()
    }

    /// Cancels and forgets a download that is in flight, waiting, paused or failed.
    func cancelDownload(guid: String) {
        guard teardownTransfer(guid: guid) else { return }
        removeRecordUnlessDownloaded(guid: guid)
    }

    /// Today's cancel: drops the transfer, retires its task and cancels it, clears the row and any
    /// pending protected entry, and deletes saved resume data. Does not touch the record: a delete lets the
    /// store remove it in the same transaction as the manifest row.
    @discardableResult
    private func teardownTransfer(guid: String) -> Bool {
        guard invalidateCompletedTransfer(guid: guid) else { return false }
        // Cancellation can enter the transaction owner's rollback before returning to main.
        onSourceMutationWillBegin?(guid)
        transferTokens.removeValue(forKey: guid)
        transferHandles.removeValue(forKey: guid)?.cancel()
        if let taskIdentifier = retireBackgroundTask(guid: guid) {
            transport.cancel(taskIdentifier: taskIdentifier)
        }
        activeDownloads.removeValue(forKey: guid)
        clearPendingProtectedDownload(guid: guid)
        removeResumeData(for: guid)
        if sourcesAreSettled { onSourceMutationDidSettle?() }
        return true
    }

    /// Drops the record of a download that never finished. Waits for readiness, because before it
    /// `downloadedFiles` is still empty and a finished download would look unfinished.
    private func removeRecordUnlessDownloaded(guid: String) {
        whenReady { manager in
            guard manager.activeDownloads[guid] == nil, !manager.isDownloaded(guid) else { return }
            manager.removeRecord(guid: guid)
        }
    }

    /// Drops `guid`'s live task from the maps and remembers its identifier as retired, so no callback for
    /// it is accepted again. Returns the identifier, or nil when `guid` has no live task.
    @discardableResult
    private func retireBackgroundTask(guid: String) -> Int? {
        guard let taskIdentifier = backgroundTasks.removeValue(forKey: guid) else { return nil }
        retiredBackgroundTasks.insert(taskIdentifier)
        backgroundTokens.removeValue(forKey: taskIdentifier)
        return taskIdentifier
    }

    func redownloadEpisode(guid: String, audioUrl: String, authHeaders: [String: String]? = nil,
                           privacyMode: Bool = false, podcastUrl: String) {
        guard !podcastUrl.isEmpty, !audioUrl.isEmpty else { return }
        startDownload(context: DownloadTaskSourceContext(guid: guid, podcastURL: podcastUrl,
            originalAudioURL: audioUrl, isUserRequestedReplacement: true),
            audioUrl: audioUrl, authHeaders: authHeaders, privacyMode: privacyMode)
    }

    // MARK: - Download

    /// Start downloading an episode for offline listening.
    ///
    /// For protected feeds, pass `authHeaders` with the `Authorization` header,
    /// and `podcastUrl` (the feed URL) so an interruption can be recovered
    /// from. Note: protected-feed downloads use a foreground session
    /// (background sessions strip custom auth headers), so unlike public-feed
    /// downloads they do not survive app termination via the OS's own
    /// background session. Instead, this records a pending-download entry —
    /// never the header itself — and `resumePendingProtectedDownloads()`
    /// re-triggers it at the next app launch.
    func downloadEpisode(guid: String, audioUrl: String, authHeaders: [String: String]? = nil,
                         privacyMode: Bool = false, podcastUrl: String? = nil, cellularAllowed: Bool = true) {
        startDownload(context: DownloadTaskSourceContext(guid: guid, podcastURL: podcastUrl,
            originalAudioURL: audioUrl), audioUrl: audioUrl, authHeaders: authHeaders, privacyMode: privacyMode,
            cellularAllowed: cellularAllowed)
    }

    // MARK: - Requests

    /// Start a download and remember what it is. A request `startDownload` refuses outright (the file is
    /// already on disk, or there is no usable audio URL) is not remembered either: it neither creates nor
    /// merges a record.
    ///
    /// During the launch window, until the manager is ready and `rehydrate()` has finished, a request is held
    /// and decided in order when rehydration ends, so it sees the paused rows, live tasks and records it must
    /// not undo or duplicate. The row therefore appears at once only after that window, which a cold launch
    /// closes within moments; with a failed initialization a held request waits for `retryInitialization()`.
    func download(_ request: DownloadRequest, cellularAllowed requested: Bool = true) {
        guard hasRehydrated else {
            logger.debug("Holding the request for \(request.guid) until launch rehydration finishes")
            heldRequests.append { $0.download(request, cellularAllowed: requested) }
            return
        }
        let cellularAllowed = resolvedCellularAllowed(requested)
        if downloadURL(for: request.audioUrl, privacyMode: request.privacyMode) != nil, !isDownloaded(request.guid) {
            recordRequest(request, cellularAllowed: cellularAllowed)
        }
        downloadEpisode(guid: request.guid, audioUrl: request.audioUrl, authHeaders: request.authHeaders,
                        privacyMode: request.privacyMode, podcastUrl: request.podcastUrl,
                        cellularAllowed: cellularAllowed)
    }

    /// Accepts only after the exact credential-free request is readable from the owner file.
    /// The existing Void controls remain fire-and-forget; discovery processing uses this receipt.
    func acceptDownload(_ request: DownloadRequest, cellularAllowed requested: Bool = true,
                        origin: DownloadDiscoveryOrigin? = nil,
                        isUserRequestedReplacement: Bool = false) async throws -> DownloadAcceptance {
        try await waitUntilReady()
        await rehydrationTask?.value
        try Task.checkCancellation()
        guard hasRehydrated, request.guid == request.record.guid,
              request.audioUrl == request.record.audioUrl,
              (request.podcastUrl ?? "") == request.record.podcastUrl,
              let url = downloadURL(for: request.audioUrl, privacyMode: request.privacyMode) else {
            throw DownloadAcceptanceError.invalidRequest
        }
        let guid = request.guid
        if let origin, !acceptedDownloadOriginIsAuthorized(origin) { throw DownloadAcceptanceError.unavailable }
        if let local = downloadedFiles[guid], !isUserRequestedReplacement {
            let identity = try await sourceMetadataStore.verifiedIdentity(guid: guid, fileURL: local)
            try Task.checkCancellation()
            if let origin, !acceptedDownloadOriginIsAuthorized(origin) { throw CancellationError() }
            guard downloadedFiles[guid] == local, let identity,
                  identity.podcastURL == request.podcastUrl,
                  identity.originalAudioURL == request.audioUrl else {
                throw DownloadAcceptanceError.conflictingRequest
            }
            return .alreadyCompleted(identity)
        }
        let cellularAllowed = resolvedCellularAllowed(requested)
        let headers: [String: String]
        if let supplied = request.authHeaders, !supplied.isEmpty { headers = supplied }
        else if let feed = request.podcastUrl, !feed.isEmpty, let header = authHeaderResolver(feed) {
            headers = ["Authorization": header]
        } else { headers = [:] }
        let requiresCredentials = !headers.isEmpty
        // A protected request without a feed cannot be reauthenticated after a process ends.
        guard !requiresCredentials || !(request.podcastUrl ?? "").isEmpty else {
            throw DownloadAcceptanceError.invalidRequest
        }
        if hasLiveTransfer(guid: guid) {
            guard activeDownloads[guid]?.status != .paused else { throw DownloadAcceptanceError.unavailable }
            let token = transferTokens[guid]
            let rowID = activeDownloads[guid]?.id
            let receipt = try await sourceMetadataStore.acceptedRequest(guid: guid)
            try Task.checkCancellation()
            guard token == transferTokens[guid], rowID == activeDownloads[guid]?.id,
                  hasLiveTransfer(guid: guid), activeDownloads[guid]?.status != .paused,
                  let receipt, acceptedOriginIsAuthorized(receipt) else { throw DownloadAcceptanceError.unavailable }
            let payload = receipt.payload
            guard payload.context.guid == guid, payload.context.podcastURL == request.podcastUrl,
                  payload.context.originalAudioURL == request.audioUrl,
                  token == nil || token == payload.context.transferID,
                  payload.context.isUserRequestedReplacement == isUserRequestedReplacement,
                  payload.download.privacyMode == request.privacyMode,
                  payload.download.cellularAllowed == cellularAllowed,
                  payload.requestURL == url, payload.requiresCredentials == requiresCredentials,
                  payload.origin == origin else { throw DownloadAcceptanceError.conflictingRequest }
            return .accepted(receipt)
        }
        let token = UUID()
        let context = DownloadTaskSourceContext(guid: guid, podcastURL: request.podcastUrl,
            originalAudioURL: request.audioUrl, isUserRequestedReplacement: isUserRequestedReplacement,
            transferID: token)
        let waiting = requiresCredentials && mustWaitForWiFi(cellularAllowed: cellularAllowed)
        let payload = DownloadAcceptancePayload(context: context,
            download: mergedRequestRecord(request, cellularAllowed: cellularAllowed), requestURL: url,
            requiresCredentials: requiresCredentials, waiting: waiting ? .wifi : .none, origin: origin)
        try payload.validate()
        // Reserve the existing transfer slot without publishing a downloading/waiting row. Explicit
        // cancellation removes this token and tombstones authority; the source actor checks both sides
        // of its commit boundary and the main actor checks the token after returning.
        transferTokens[guid] = token
        do {
            let receipt = try await sourceMetadataStore.acceptRequest(payload)
            try Task.checkCancellation()
            guard transferTokens[guid] == token, acceptedOriginIsAuthorized(receipt) else { throw CancellationError() }
            postRetirementTransfers[guid] = token
            acceptedRequestReceipts[guid] = receipt
            setRecord(receipt.payload.download)
            startDownload(context: context, audioUrl: request.audioUrl, authHeaders: headers,
                privacyMode: request.privacyMode, cellularAllowed: cellularAllowed,
                acceptedReceipt: receipt, resolvedHeaders: headers)
            return .accepted(receipt)
        } catch {
            if transferTokens[guid] == token { transferTokens.removeValue(forKey: guid) }
            throw error
        }
    }

    /// Replace a finished download and remember what it is. Refused, like `redownloadEpisode`, without a feed URL
    /// or a usable audio URL, and then nothing is recorded. Held during the launch window like `download(_:)`.
    func redownload(_ request: DownloadRequest) {
        guard hasRehydrated else {
            logger.debug("Holding the replacement for \(request.guid) until launch rehydration finishes")
            heldRequests.append { $0.redownload(request) }
            return
        }
        guard let podcastUrl = request.podcastUrl, !podcastUrl.isEmpty,
              downloadURL(for: request.audioUrl, privacyMode: request.privacyMode) != nil else { return }
        recordRequest(request)
        redownloadEpisode(guid: request.guid, audioUrl: request.audioUrl, authHeaders: request.authHeaders,
                          privacyMode: request.privacyMode, podcastUrl: podcastUrl)
    }

    /// Writes the request's record before the transfer starts, so a row has its title at once and a relaunch
    /// mid-download can still name it.
    ///
    /// A request for a transfer already in flight is refused by `startDownload`, so it leaves the record alone
    /// too (`hasLiveTransfer`). The refusals that are not about a transfer in flight (a file already on disk, an
    /// unusable audio URL) are screened by `download(_:)` before it gets here.
    ///
    /// A re-request (a retry, a replacement) keeps what the record already knows: its creation date and a
    /// captured cleanup policy, and any detail the new request lacks. It clears the last failure and the pause flag.
    private func recordRequest(_ request: DownloadRequest, cellularAllowed: Bool = true) {
        if hasLiveTransfer(guid: request.guid) { return }
        setRecord(mergedRequestRecord(request, cellularAllowed: cellularAllowed))
    }

    private func mergedRequestRecord(_ request: DownloadRequest, cellularAllowed: Bool) -> DownloadRecord {
        var record = request.record
        record.cellularAllowed = cellularAllowed
        if let existing = records[request.guid] {
            if record.podcastUrl.isEmpty { record.podcastUrl = existing.podcastUrl }
            record.artworkUrl = record.artworkUrl ?? existing.artworkUrl
            record.durationSeconds = record.durationSeconds ?? existing.durationSeconds
            record.pubDate = record.pubDate ?? existing.pubDate
            record.episodeDescription = record.episodeDescription ?? existing.episodeDescription
            record.capturedCleanupPolicy = record.capturedCleanupPolicy ?? existing.capturedCleanupPolicy
            record.playedBeforeLanding = existing.playedBeforeLanding
            record.createdAt = existing.createdAt
        }
        record.failure = nil
        record.isPaused = false
        return record
    }

    /// Statuses a request (a tap, Siri, an automatic download) may replace with a fresh transfer. A
    /// paused row is the user's decision, so only the manager's own controls override it (`isRestart`):
    /// an automatic download refresh must not undo a pause. Any status added later is restarted by a
    /// control too, not by a request, unless it joins this set on purpose.
    static let requestReplaceableStatuses: Set<DownloadStatus> = [.failed]

    /// A transfer a request must not duplicate or override: a token is held, or a row a request may not
    /// replace is showing (anything but `requestReplaceableStatuses`, so a paused row is live to a request).
    /// `recordRequest` reads the same rule, so a refused request never rewrites the record either.
    private func hasLiveTransfer(guid: String) -> Bool {
        transferTokens[guid] != nil
            || (activeDownloads[guid].map { !Self.requestReplaceableStatuses.contains($0.status) } ?? false)
    }

    /// The URL a download of `audioUrl` fetches (P3 applied when `privacyMode`), or nil when there is none:
    /// an empty string, or one `URL(string:)` rejects. `startDownload` refuses what this returns nil for.
    private func downloadURL(for audioUrl: String, privacyMode: Bool) -> URL? {
        URL(string: privacyMode ? TrackingURLStripper.strip(audioUrl).url : audioUrl)
    }

    private func startDownload(context: DownloadTaskSourceContext, audioUrl: String,
                               authHeaders: [String: String]?, privacyMode: Bool, cellularAllowed requested: Bool = true,
                               isRestart: Bool = false, acceptedReceipt: DownloadRequestReceipt? = nil,
                               resolvedHeaders: [String: String]? = nil,
                               releaseAcceptedWait: Bool = false) {
        var context = context
        let guid = context.guid
        let cellularAllowed = resolvedCellularAllowed(requested)
        // The transfer token is the real in-flight guard. Past it, a request may replace only a failed row
        // (`hasLiveTransfer`, which `recordRequest` also reads); the manager's own controls (`isRestart`:
        // Resume with no saved data, Retry) may replace any row that has no live transfer.
        let acceptedToken = acceptedReceipt?.payload.context.transferID
        guard acceptedReceipt == nil || acceptedReceipt?.payload.context == context,
              transferTokens[guid] == nil || (acceptedToken != nil && transferTokens[guid] == acceptedToken),
              acceptedReceipt != nil || isRestart || !hasLiveTransfer(guid: guid),
              context.isUserRequestedReplacement || !isDownloaded(guid) else { return }
        guard let url = acceptedReceipt?.payload.requestURL ?? downloadURL(for: audioUrl, privacyMode: privacyMode) else { return }
        // A fresh transfer invalidates any partial data an earlier attempt left (an Interrupted row may
        // have harvested some). Resume and Retry read it before they get here.
        removeResumeData(for: guid)
        let headers: [String: String]
        if let resolvedHeaders { headers = resolvedHeaders }
        else if let authHeaders, !authHeaders.isEmpty { headers = authHeaders }
        else if let feed = context.podcastURL, !feed.isEmpty, let header = authHeaderResolver(feed) {
            headers = ["Authorization": header]
        } else { headers = [:] }
        // Background sessions drop the Authorization header, so a protected download can't wait on the
        // Wi-Fi-only session. Hold it as a pending entry instead: the app starts it when it comes to the
        // front on a network that allows it. A feed URL is what lets the app
        // look the header up again, so without one there is nothing to resume from and nothing is held.
        if !headers.isEmpty,
           (!releaseAcceptedWait && acceptedReceipt?.payload.waiting == .wifi) || mustWaitForWiFi(cellularAllowed: cellularAllowed),
           let feed = context.podcastURL, !feed.isEmpty {
            persistPendingProtectedDownload(guid: guid, entry: PendingProtectedDownload(
                audioUrl: audioUrl, podcastUrl: feed, privacyMode: privacyMode, cellularAllowed: false,
                isUserRequestedReplacement: context.isUserRequestedReplacement))
            activeDownloads[guid] = DownloadTask(guid: guid, url: audioUrl, progress: 0, status: .waitingForWiFi,
                                                 isProtected: true)
            if let acceptedToken, transferTokens[guid] == acceptedToken {
                transferTokens.removeValue(forKey: guid)
            }
            logger.info("Holding protected download \(guid) until Wi-Fi")
            return
        }
        let token = acceptedToken ?? UUID()
        context.transferID = token
        let acceptedContext = context
        let session: DownloadSessionKind = cellularAllowed ? .anyNetwork : .wifiOnly
        transferTokens[guid] = token
        activeDownloads[guid] = DownloadTask(guid: guid, url: audioUrl, progress: 0, status: .downloading,
                                             session: session, isProtected: !headers.isEmpty)
        if !headers.isEmpty, let feed = context.podcastURL {
            persistPendingProtectedDownload(guid: guid, entry: PendingProtectedDownload(audioUrl: audioUrl,
                podcastUrl: feed, privacyMode: privacyMode, cellularAllowed: cellularAllowed,
                isUserRequestedReplacement: context.isUserRequestedReplacement))
        }
        let operationID = UUID()
        let transfer = Task {
            var responseStatus: Int?
            defer {
                ownedTasks.removeValue(forKey: operationID)
                if transferTokens[guid] == token { transferHandles.removeValue(forKey: guid) }
            }
            do {
                try await waitUntilReady()
                try Task.checkCancellation()
                guard transferTokens[guid] == token else { throw CancellationError() }
                guard acceptedContext.isUserRequestedReplacement || !isDownloaded(guid) else {
                    finishTransfer(guid: guid, token: token)
                    return
                }
                let generation: UInt64
                if let acceptedReceipt {
                    guard acceptedOriginIsAuthorized(acceptedReceipt),
                          let current = try await sourceMetadataStore.acceptedRequest(guid: guid),
                          current == acceptedReceipt || current == DownloadRequestReceipt(
                            generation: acceptedReceipt.generation, payload: acceptedReceipt.payload.permittingCellular()),
                          acceptedOriginIsAuthorized(current) else {
                        throw CancellationError()
                    }
                    generation = current.generation
                } else {
                    generation = try await sourceMetadataStore.acceptTransfer(guid: guid, id: token)
                }
                try Task.checkCancellation()
                guard transferTokens[guid] == token else { throw CancellationError() }
                admitAfterRetirement(guid: guid, token: token)
                if !headers.isEmpty {
                    var request = URLRequest(url: url)
                    request.applyYourPodsUserAgent()
                    for (key, value) in headers { request.setValue(value, forHTTPHeaderField: key) }
                    let (temporary, response) = try await protectedDownloader(request)
                    responseStatus = (response as? HTTPURLResponse)?.statusCode
                    let completed: CompletedDownloadRecoveryRecord
                    let staged: URL
                    do {
                        try Task.checkCancellation()
                        guard transferTokens[guid] == token else { throw CancellationError() }
                        completed = try completedRecord(context: acceptedContext, token: token,
                            responseStatus: responseStatus, requestURL: url, generation: generation,
                            mimeType: response.mimeType)
                        staged = try await sourceMetadataStore.retainCompletedDownload(temporaryURL: temporary, record: completed)
                    } catch {
                        // A foreground response's temp file belongs to us even when validation declines it.
                        // If retention moved it already this is a no-op; the prepared unit remains intact.
                        await sourceMetadataStore.discardUnretainedTemporaryDownload(temporary)
                        throw error
                    }
                    completedTransfers[guid] = completed
                    // Registration precedes scheduling, including for the foreground owner. A foreground
                    // finalization counts against the any-network session, as the single counter did.
                    let sessionIdentifier = Self.backgroundSessionIdentifier
                    pendingFinalizations[sessionIdentifier, default: 0] += 1
                    let finalization = enqueueFinalization(context: acceptedContext, token: token, staged: staged,
                        responseStatus: (response as? HTTPURLResponse)?.statusCode, requestURL: url,
                        sessionIdentifier: sessionIdentifier, completed: completed)
                    transferHandles[guid] = finalization
                    await withTaskCancellationHandler { await finalization.value }
                        onCancel: { finalization.cancel() }
                } else {
                    // Public feed: a background session, the Wi-Fi-only one when cellular isn't allowed.
                    let taskIdentifier = try transport.start(context: acceptedContext, url: url, session: session)
                    backgroundTasks[guid] = taskIdentifier
                    backgroundTokens[taskIdentifier] = token
                    logger.info("Started background download for \(guid) on \(session.rawValue, privacy: .public)")
                }
            } catch {
                if let acceptedReceipt, !acceptedOriginIsAuthorized(acceptedReceipt) {
                    // Lost admission is dormant work, not terminal failure or permission to relabel it.
                    finishTransfer(guid: guid, token: token)
                } else {
                    failTransfer(guid: guid, token: token, requestURL: url, reason: failureReason(for: error, responseStatus: responseStatus),
                                 step: "start")
                }
            }
        }
        transferHandles[guid] = transfer
        ownedTasks[operationID] = transfer
    }

    private func completedRecord(context: DownloadTaskSourceContext, token: UUID,
                                 responseStatus: Int?, requestURL: URL, generation acceptedGeneration: UInt64? = nil,
                                 mimeType: String? = nil) throws -> CompletedDownloadRecoveryRecord {
        if let responseStatus, !(200..<300).contains(responseStatus) {
            throw DownloadSourceMetadataStore.MutationError.rejectedResponse
        }
        let generation = try acceptedGeneration ?? sourceMetadataStore.completedRecovery.generation(guid: context.guid, id: token)
        let record = records[context.guid] ?? DownloadRecord(guid: context.guid, title: "", podcastTitle: "",
            podcastUrl: context.podcastURL ?? "", audioUrl: context.originalAudioURL ?? requestURL.absoluteString,
            artworkUrl: nil, durationSeconds: nil, pubDate: nil, episodeDescription: nil)
        return CompletedDownloadRecoveryRecord(transferID: token, generation: generation, context: context,
            download: record, responseStatus: responseStatus, requestURL: requestURL,
            fileExtension: DownloadFileExtension.audio(requestURL: requestURL, mimeType: mimeType))
    }

    /// Cancellation is acknowledged only once restart can no longer replay this transfer. If neither an
    /// atomic tombstone nor authority unlink succeeds, preserve the row and surface the existing failure.
    private func invalidateCompletedTransfer(guid: String) -> Bool {
        do {
            try sourceMetadataStore.completedRecovery.invalidate(guid: guid)
            retiredTransferGuids.insert(guid)
            postRetirementTransfers.removeValue(forKey: guid)
            completedTransfers.removeValue(forKey: guid)
            acceptedRequestReceipts.removeValue(forKey: guid)
            enqueueMutation(guid: guid, announcesSourceMutation: false) {
                do { try await self.sourceMetadataStore.discardRetiredCompletedDownloads(guid: guid) }
                catch { self.logger.error("Retired download cleanup will retry at launch: \(error.localizedDescription)") }
            }
            return true
        } catch {
            mutationFailures[guid] = "Download deletion failed."
            if let url = records[guid].flatMap({ URL(string: $0.audioUrl) }) {
                markDownloadFailed(guid: guid, url: url, reason: failureReason(for: error) ?? .interrupted)
            }
            logger.error("Could not durably retire download; its row is retained: \(error.localizedDescription)")
            return false
        }
    }

    private func restoreCompletedTransfers(_ completed: [CompletedDownloadRecoveryRecord]) {
        for record in completed {
            let guid = record.context.guid
            // The captured recovery snapshot predates the awaited display-record read. A cancellation
            // during that read must win before any cached unit, display metadata or Failed row is restored.
            guard !isLocallyRetired(guid: guid, transferID: record.transferID) else {
                logger.debug("Skipped a completed transfer retired during startup")
                continue
            }
            guard transferTokens[guid] == nil else { continue }
            completedTransfers[guid] = record
            if records[guid] == nil { setRecord(record.download) }
            if record.automaticRetryExhausted && record.transaction?.committed != true {
                markDownloadFailed(guid: guid, url: record.requestURL, reason: records[guid]?.failure ?? .interrupted)
            } else { resumeCompletedTransfer(record) }
        }
    }

    private func resumeCompletedTransfer(_ record: CompletedDownloadRecoveryRecord) {
        let guid = record.context.guid
        let token = record.transferID
        transferTokens[guid] = token
        activeDownloads[guid] = DownloadTask(guid: guid, url: record.requestURL.absoluteString, progress: 1,
            status: .downloading, session: record.download.sessionKind)
        let sessionIdentifier = Self.sessionIdentifier(for: record.download.sessionKind)
        pendingFinalizations[sessionIdentifier, default: 0] += 1
        transferHandles[guid] = enqueueFinalization(context: record.context, token: token,
            staged: sourceMetadataStore.completedRecovery.payloadURL(record), responseStatus: record.responseStatus,
            requestURL: record.requestURL, sessionIdentifier: sessionIdentifier, completed: record)
    }

    /// Waits before each retry of a finalization that failed for a reason that may pass, in order; when they run out
    /// the download fails. The finished file is kept, in its staged name, for the whole time.
    @ObservationIgnored var finalizationRetryDelays: [Duration] = [.seconds(2), .seconds(10)]

    /// Whether a finalization that ended in `error` may succeed if it is tried again. The store's own verdicts (a
    /// refused response, a source conflict, a file already downloaded, an unsafe path, a failed rollback) and
    /// cancellation are decisions. Anything else is an I/O error or a launch repair that failed, and those pass:
    /// a disk that had no room for the small map writes, a repair that the next attempt completes.
    static func isRetryableFinalizationFailure(_ error: Error) -> Bool {
        if error is CancellationError { return false }
        if error is DownloadSourceMetadataStore.MutationError { return false }
        return true
    }

    private func enqueueFinalization(context: DownloadTaskSourceContext, token: UUID, staged: URL,
                                     responseStatus: Int?, requestURL: URL,
                                     sessionIdentifier: String, completed: CompletedDownloadRecoveryRecord? = nil) -> Task<Void, Never> {
        enqueueMutation(guid: context.guid) {
            // The system's completion handler waits for this finalization, but not for a retry's wait: the bytes are
            // already ours, in the staged file, and a handler held through the wait would keep iOS's background
            // assertion alive for nothing.
            var holdsHandshake = true
            @MainActor func releaseHandshake() {
                guard holdsHandshake else { return }
                holdsHandshake = false
                self.pendingFinalizations[sessionIdentifier, default: 0] -= 1
                self.drainBackgroundCompletionIfReady(forSessionIdentifier: sessionIdentifier)
            }
            defer { releaseHandshake() }
            var retries = 0
            while true {
                do {
                    try await self.commitFinalization(context: context, token: token, staged: staged,
                                                      responseStatus: responseStatus, requestURL: requestURL, completed: completed)
                    break
                } catch {
                    // A finished download is not thrown away for a failure that may pass. The store hands the bytes
                    // back to the staged name when it rolls back, so the file is still there to commit again.
                    let mayPass = Self.isRetryableFinalizationFailure(error) && self.transferTokens[context.guid] == token
                        && !Task.isCancelled && self.fileManager.fileExists(atPath: staged.path)
                    if mayPass, retries < self.finalizationRetryDelays.count {
                        let delay = self.finalizationRetryDelays[retries]
                        retries += 1
                        releaseHandshake()
                        self.logger.error("Finishing a download failed for a reason that may pass; the file is kept and the commit retried (attempt \(retries)): \(error.localizedDescription)")
                        await self.sleepBeforeRetry(delay)
                        continue
                    }
                    // Out of retries (a disk still full): the file waits for the user's Retry instead of a whole new
                    // download.
                    if mayPass {
                        if let completed {
                            do { try await self.sourceMetadataStore.exhaustAutomaticFinalization(completed) }
                            catch { self.logger.error("Could not persist finalization retry exhaustion: \(error.localizedDescription)") }
                        } else { self.keepFinishedDownload(staged, guid: context.guid) }
                    }
                    self.failTransfer(guid: context.guid, token: token, requestURL: requestURL,
                        reason: self.failureReason(for: error, responseStatus: responseStatus), step: "finalize")
                    if case DownloadSourceMetadataStore.MutationError.rollbackFailed = error {
                        self.mutationFailures[context.guid] = "Download rollback failed; recovery copy retained."
                        self.logger.error("Download rollback failed; recovery copy retained")
                    }
                    break
                }
            }
            await self.sourceMetadataStore.discardStagedDownload(staged)
        }
    }

    /// One attempt at installing a finished, staged download. Throws without installing anything: the store rolls
    /// back, and hands the bytes back to `staged`.
    private func commitFinalization(context: DownloadTaskSourceContext, token: UUID, staged: URL,
                                    responseStatus: Int?, requestURL: URL,
                                    completed: CompletedDownloadRecoveryRecord? = nil) async throws {
        try await waitUntilReady()
        try Task.checkCancellation()
        guard transferTokens[context.guid] == token else { throw CancellationError() }
        let ext = DownloadFileExtension.audio(requestURL: requestURL, mimeType: nil)
        let destination = downloadsDirectory.appendingPathComponent("\(safeFilePrefix(for: context.guid)).\(ext)")
        let local: URL
        if let completed { local = try await sourceMetadataStore.commitCompletedDownload(completed) }
        else {
            local = try await sourceMetadataStore.commitStagedDownload(context: context,
                stagedURL: staged, destination: destination, responseStatus: responseStatus)
        }
        if let receipt = try? await sourceMetadataStore.acceptedRequest(guid: context.guid),
           receipt.payload.context.transferID == token {
            beginAcceptedTerminal(token)
            defer { endAcceptedTerminal(token) }
            var terminal = records[context.guid] ?? receipt.payload.download
            terminal.failure = nil
            terminal.isPaused = false
            terminal.playedBeforeLanding = false
            guard let settled = try await sourceMetadataStore.settleAcceptedRequest(receipt, record: terminal) else {
                throw CancellationError()
            }
            if clearAcceptedRequestReceipt(receipt), var current = records[context.guid],
               current.cellularAllowed != settled.cellularAllowed {
                // Preserve the live played-before-landing bit until the existing cleanup below consumes it.
                current.cellularAllowed = settled.cellularAllowed
                setRecord(current)
            }
        }
        await beforePublishingCommittedDownload?(context.guid, local)
        // The source transaction has settled. Publish its actual disk path even if
        // cancellation retired this transfer while hopping back to MainActor. The
        // mutation tail orders this publication before later replacements/deletions.
        downloadedFiles[context.guid] = local
        fileSizes[context.guid] = nil    // a replacement can keep the path
        advanceSettledSourceRevision()
        // Retired work must still leave a newer transfer's status and handles alone.
        finishTransfer(guid: context.guid, token: token)
        // The file is on disk: its record no longer carries a failure or a pause, and the new file may put the device over the limit.
        let playedBeforeLanding = records[context.guid]?.playedBeforeLanding == true
        if var record = records[context.guid], record.failure != nil || record.isPaused || record.playedBeforeLanding {
            record.failure = nil
            record.isPaused = false
            record.playedBeforeLanding = false
            setRecord(record)
        }
        enforceStorageLimit(keeping: [context.guid])
        await publishVerifiedCompletion(context: context, fileURL: local)
        if let completed {
            do { try await sourceMetadataStore.retireCompletedDownload(id: completed.transferID) }
            catch { logger.error("Committed download cleanup will retry at launch: \(error.localizedDescription)") }
            if completedTransfers[context.guid]?.transferID == completed.transferID {
                completedTransfers.removeValue(forKey: context.guid)
            }
        }
        // Last, so a cleanup that deletes the file queues behind this finalization, after the transcript hook has read it.
        if playedBeforeLanding {
            onPlayedEpisodeLanded?(context.guid, records[context.guid]?.podcastUrl ?? context.podcastURL ?? "")
        }
    }

    private func publishVerifiedCompletion(context: DownloadTaskSourceContext, fileURL: URL) async {
        guard let observer = onVerifiedDownloadCompleted, !Task.isCancelled, isReady,
              let feed = context.podcastURL, !feed.isEmpty,
              let audio = context.originalAudioURL, !audio.isEmpty else { return }
        do {
            let identity = try await sourceMetadataStore.verifiedIdentity(guid: context.guid, fileURL: fileURL)
            try Task.checkCancellation()
            guard downloadedFiles[context.guid] == fileURL, let identity,
                  identity.podcastURL == feed, identity.originalAudioURL == audio else { return }
            observer(VerifiedDownloadCompletion(episodeID: TranscriptEpisodeID(feedURL: feed, guid: context.guid),
                inputSource: identity))
        } catch {
            logger.debug("Completed download could not be verified for publisher transcript capture")
        }
    }

    /// Synchronous intent registration orders same-GUID mutations before either task can suspend.
    @discardableResult
    private func enqueueMutation(guid: String, announcesSourceMutation: Bool = true, operation: @escaping @MainActor () async -> Void) -> Task<Void, Never> {
        if announcesSourceMutation { onSourceMutationWillBegin?(guid) }
        let previous = mutationTails[guid]
        let id = UUID()
        mutationTokens[guid] = id
        let task = Task {
            if let previous { await previous.value }
            if announcesSourceMutation { onSourceMutationWillBegin?(guid) }
            await operation()
            ownedTasks.removeValue(forKey: id)
            if mutationTokens[guid] == id {
                mutationTails.removeValue(forKey: guid)
                mutationTokens.removeValue(forKey: guid)
            }
            if sourcesAreSettled { onSourceMutationDidSettle?() }
        }
        ownedTasks[id] = task
        mutationTails[guid] = task
        return task
    }

    private func finishTransfer(guid: String, token: UUID) {
        guard transferTokens[guid] == token else { return }
        transferTokens.removeValue(forKey: guid)
        transferHandles.removeValue(forKey: guid)
        retireBackgroundTask(guid: guid)
        clearPendingProtectedDownload(guid: guid)
        activeDownloads.removeValue(forKey: guid)
    }

    /// Ends a transfer that went wrong. A nil `reason` is a cancel on purpose: nothing is surfaced. `step` names
    /// where the transfer ended, for the log.
    private func failTransfer(guid: String, token: UUID, requestURL: URL, reason: DownloadFailureReason?, step: String) {
        guard transferTokens[guid] == token else { return }
        if reason == nil {
            // Pause, cancel and delete drop the token before cancelling, so a reasonless end that still holds it is
            // usually not the user's. It shows no row and no error, so this line is the only trace.
            logger.error("⟦dl-drop⟧ a download ended with no failure reason step=\(step, privacy: .public) guid=\(guid, privacy: .private)")
        }
        if let receipt = acceptedRequestReceipts[guid], receipt.payload.context.transferID == token {
            beginAcceptedTerminal(token)
            let operationID = UUID()
            let sessionIdentifier = Self.sessionIdentifier(for: activeDownloads[guid]?.session ?? .anyNetwork)
            pendingFinalizations[sessionIdentifier, default: 0] += 1
            let operation = Task {
                defer {
                    endAcceptedTerminal(token)
                    ownedTasks.removeValue(forKey: operationID)
                    pendingFinalizations[sessionIdentifier, default: 0] -= 1
                    drainBackgroundCompletionIfReady(forSessionIdentifier: sessionIdentifier)
                }
                var terminal = records[guid] ?? receipt.payload.download
                terminal.failure = reason ?? .interrupted
                terminal.isPaused = false
                do {
                    guard let settled = try await sourceMetadataStore.settleAcceptedRequest(receipt, record: terminal),
                          transferTokens[guid] == token else { return }
                    clearAcceptedRequestReceipt(receipt)
                    finishTransfer(guid: guid, token: token)
                    setRecord(settled)
                    if let reason { markDownloadFailed(guid: guid, url: requestURL, reason: reason) }
                } catch {
                    logger.error("Could not durably settle accepted download failure: \(error.localizedDescription)")
                    guard transferTokens[guid] == token else { return }
                    // The transport has ended even though its owner write failed. Retire only runtime
                    // registration, leaving the accepted receipt intact for a later bounded recovery.
                    // Download Now may already have published its exact permitted successor while
                    // settlement awaited I/O. Do not restore the captured, older network policy.
                    if acceptedRequestReceipts[guid] == DownloadRequestReceipt(generation: receipt.generation,
                        payload: receipt.payload.permittingCellular()) {
                        terminal.cellularAllowed = true
                    }
                    finishTransfer(guid: guid, token: token)
                    setRecord(terminal)
                    markDownloadFailed(guid: guid, url: requestURL, reason: terminal.failure ?? .interrupted)
                    // Join the ordered failure-record attempt before releasing the background handler.
                    // This mirror is recovery context, not an acknowledgement of the failed owner write.
                    // Rehydrate retries settlement once; explicit Retry may instead replace the request.
                    await waitForRecordWrites()
                }
            }
            ownedTasks[operationID] = operation
            return
        }
        finishTransfer(guid: guid, token: token)
        if let reason { markDownloadFailed(guid: guid, url: requestURL, reason: reason) }
    }

    /// Why a transfer ended in `error`, or nil when our own task cancellation ended it.
    ///
    /// A cancellation that reaches here from URLSession was not ours: pause, cancel and Download Now retire
    /// the task first, so `acceptsCallback` drops their callbacks. The system (or a force-quit) cancelled
    /// it, and the row stays visible and retryable as "Interrupted".
    private func failureReason(for error: Error, responseStatus: Int? = nil) -> DownloadFailureReason? {
        if error is CancellationError { return nil }
        if case DownloadSourceMetadataStore.MutationError.rejectedResponse = error, let responseStatus {
            return DownloadFailureReason.from(httpStatus: responseStatus)
        }
        return DownloadFailureReason.from(error: error) ?? .interrupted
    }

    /// Releases `identifier`'s system completion handler once its events are delivered and its
    /// finalizations have settled.
    private func drainBackgroundCompletionIfReady(forSessionIdentifier identifier: String) {
        guard eventLatches[identifier]?.isDelivered == true, (pendingFinalizations[identifier] ?? 0) == 0 else { return }
        eventLatches[identifier]?.handlerReleased()
        backgroundSessionCompletionHandlers.removeValue(forKey: identifier)?()
    }

    /// Surface a failed download so the UI has something to render (and so
    /// `downloadEpisode`'s "already in flight" guard lets a retry through).
    ///
    /// Creates the entry when one is missing rather than only mutating an
    /// existing one: `activeDownloads` is pure runtime state, so a background
    /// relaunch delivering a finished-but-refused transfer has no entry to
    /// mutate, and `activeDownloads[guid]?.status = .failed` would be a silent
    /// no-op there — a failure nobody can see. The reason is kept on the record
    /// too, so it survives a relaunch.
    private func markDownloadFailed(guid: String, url: URL, reason: DownloadFailureReason) {
        if activeDownloads[guid] != nil {
            activeDownloads[guid]?.status = .failed
            activeDownloads[guid]?.failure = reason
        } else {
            activeDownloads[guid] = DownloadTask(guid: guid, url: url.absoluteString, progress: 0, status: .failed,
                                                 session: records[guid]?.sessionKind ?? .anyNetwork, failure: reason)
        }
        if var record = records[guid] {
            record.failure = reason
            setRecord(record)
        }
    }

    // MARK: - Transfer events
    //
    // The session delegate methods decode their task and hand plain values to these, so a test can drive
    // the same code through a `FakeDownloadTransport`. `taskIdentifier` is a `DownloadTaskID`.

    /// A task finished downloading to `location`, a temp file URLSession deletes when the delegate returns:
    /// own it synchronously, then finalize it through the same staged transaction as every other download.
    func handleTaskFinished(taskIdentifier: Int, context: DownloadTaskSourceContext, location: URL,
                            responseStatus: Int?, requestURL: URL, mimeType: String? = nil) {
        guard acceptsCallback(taskIdentifier: taskIdentifier, guid: context.guid, transferID: context.transferID) else { return }
        let sessionIdentifier = Self.sessionIdentifier(for: DownloadTaskID.session(of: taskIdentifier))
        let token = transferTokens[context.guid] ?? context.transferID ?? UUID()
        transferTokens[context.guid] = token
        backgroundTokens[taskIdentifier] = token
        backgroundTasks[context.guid] = taskIdentifier
        pendingFinalizations[sessionIdentifier, default: 0] += 1
        do {
            let recovery = sourceMetadataStore.completedRecovery
            if !recovery.hasOwnershipHistory(guid: context.guid) {
                // Only descriptions from older releases may create authority at cold delivery. New tasks
                // must already have their durable accepted owner, including after cancellation/relaunch.
                guard context.transferID == nil else { throw CancellationError() }
                _ = try recovery.accept(guid: context.guid, id: token)
            }
            let completed = try completedRecord(context: context, token: token,
                responseStatus: responseStatus, requestURL: requestURL, mimeType: mimeType)
            let staged = try recovery.retainCompletedDownload(temporaryURL: location, record: completed)
            completedTransfers[context.guid] = completed
            let finalization = enqueueFinalization(context: context, token: token, staged: staged,
                responseStatus: responseStatus, requestURL: requestURL, sessionIdentifier: sessionIdentifier, completed: completed)
            transferHandles[context.guid] = finalization
        } catch {
            failTransfer(guid: context.guid, token: token, requestURL: requestURL,
                         reason: failureReason(for: error, responseStatus: responseStatus), step: "retain")
            pendingFinalizations[sessionIdentifier, default: 0] -= 1
            drainBackgroundCompletionIfReady(forSessionIdentifier: sessionIdentifier)
        }
    }

    /// Bytes arrived for a task. One write per tick: this runs several times a second while a download plays out.
    func handleTaskProgress(taskIdentifier: Int, context: DownloadTaskSourceContext, written: Int64, expected: Int64) {
        guard acceptsCallback(taskIdentifier: taskIdentifier, guid: context.guid, transferID: context.transferID) else { return }
        activeDownloads[context.guid]?.recordProgress(written: written, expected: expected)
    }

    /// A task ended with `error` (a nil error is a clean finish, which `handleTaskFinished` already handled).
    func handleTaskCompleted(taskIdentifier: Int, context: DownloadTaskSourceContext, requestURL: URL?, error: Error?) {
        guard let error, acceptsCallback(taskIdentifier: taskIdentifier, guid: context.guid, transferID: context.transferID) else { return }
        if context.transferID != nil, transferTokens[context.guid] == nil {
            // A cold-launch error can arrive before transport enumeration. Validate its durable owner
            // off-main before it may create a Failed row; a later cancellation still wins on return.
            let operationID = UUID()
            let sessionIdentifier = Self.sessionIdentifier(for: DownloadTaskID.session(of: taskIdentifier))
            pendingFinalizations[sessionIdentifier, default: 0] += 1
            let operation = Task {
                defer {
                    ownedTasks.removeValue(forKey: operationID)
                    pendingFinalizations[sessionIdentifier, default: 0] -= 1
                    drainBackgroundCompletionIfReady(forSessionIdentifier: sessionIdentifier)
                }
                let owned = (try? await sourceMetadataStore.acceptsRestoredTransfer(context)) == true
                guard owned, !isLocallyRetired(guid: context.guid, transferID: context.transferID),
                      acceptsCallback(taskIdentifier: taskIdentifier, guid: context.guid, transferID: context.transferID) else {
                    retiredBackgroundTasks.insert(taskIdentifier)
                    return
                }
                do {
                    let state = try await sourceMetadataStore.requestRecoveryState(guid: context.guid)
                    guard !isLocallyRetired(guid: context.guid, transferID: context.transferID),
                          acceptsCallback(taskIdentifier: taskIdentifier, guid: context.guid, transferID: context.transferID) else { return }
                    if let state {
                        guard state.settledRecord == nil, state.receipt.payload.context == context,
                              let terminalToken = context.transferID else { return }
                        beginAcceptedTerminal(terminalToken)
                        defer { endAcceptedTerminal(terminalToken) }
                        var terminal = state.receipt.payload.download
                        terminal.failure = failureReason(for: error) ?? .interrupted
                        terminal.isPaused = false
                        guard let settled = try await sourceMetadataStore.settleAcceptedRequest(state.receipt, record: terminal),
                              !isLocallyRetired(guid: context.guid, transferID: context.transferID),
                              acceptsCallback(taskIdentifier: taskIdentifier, guid: context.guid, transferID: context.transferID) else { return }
                        if transferTokens[context.guid] == terminalToken {
                            finishTransfer(guid: context.guid, token: terminalToken)
                        }
                        retiredBackgroundTasks.insert(taskIdentifier)
                        clearAcceptedRequestReceipt(state.receipt)
                        setRecord(settled)
                        preserveResumeData(from: error, guid: context.guid)
                        markDownloadFailed(guid: context.guid, url: requestURL ?? state.receipt.payload.requestURL,
                            reason: settled.failure ?? .interrupted)
                        return
                    }
                } catch {
                    logger.error("Could not durably settle cold accepted download error: \(error.localizedDescription)")
                    return
                }
                applyTaskError(taskIdentifier: taskIdentifier, context: context, requestURL: requestURL, error: error)
            }
            ownedTasks[operationID] = operation
            return
        }
        applyTaskError(taskIdentifier: taskIdentifier, context: context, requestURL: requestURL, error: error)
    }

    private func preserveResumeData(from error: Error, guid: String) {
        // Both live and cold error delivery retain partial bytes for the same explicit Retry path.
        if records[guid] != nil,
           let data = (error as NSError).userInfo[NSURLSessionDownloadTaskResumeData] as? Data {
            saveResumeData(data, for: guid)
        }
    }

    private func applyTaskError(taskIdentifier: Int, context: DownloadTaskSourceContext, requestURL: URL?, error: Error) {
        preserveResumeData(from: error, guid: context.guid)
        let reason = failureReason(for: error)
        logger.error("Download failed for \(context.guid): \(error.localizedDescription)")
        // The URL is only what a Failed row shows. A task that reports no request (one recreated from
        // resume data may not) must still release its token, so resolve a URL first and branch on the token.
        let url = requestURL ?? context.originalAudioURL.flatMap { URL(string: $0) } ?? downloadsDirectory
        if let token = transferTokens[context.guid] {
            transferHandles[context.guid]?.cancel()
            failTransfer(guid: context.guid, token: token, requestURL: url, reason: reason, step: "taskError")
        } else {
            // Delivery after a relaunch, before anything is tracked: still give the failure a row.
            markDownloadFailed(guid: context.guid, url: url, reason: reason ?? .interrupted)
        }
    }

    /// A session delivered all its queued events. Its system completion handler is called as soon as
    /// that session's finalizations have settled (immediately when none are pending). A nil identifier
    /// is the any-network session.
    func completeBackgroundEvents(forSessionIdentifier identifier: String?) {
        let key = Self.sessionIdentifier(for: Self.sessionKind(forIdentifier: identifier))
        eventLatches[key, default: BackgroundEventLatch()].eventsDelivered(
            at: clock(), handlerWaiting: backgroundSessionCompletionHandlers[key] != nil)
        drainBackgroundCompletionIfReady(forSessionIdentifier: key)
    }

    func deleteDownload(guid: String) {
        // Launch can run the storage limit twice before the first run's evictions settle: a delete
        // already queued for this episode covers it, unless a new transfer started since and needs tearing down.
        guard !queuedDeleteGuids.contains(guid) || transferTokens[guid] != nil || activeDownloads[guid] != nil else {
            logger.debug("Delete already queued for this download; skipped")
            return
        }
        onSourceMutationWillBegin?(guid)
        guard teardownTransfer(guid: guid) else { return }
        queuedDeleteGuids.insert(guid)
        let fallback = downloadedFiles[guid]
        pendingDeletes += 1
        enqueueMutation(guid: guid) {
            do {
                try await self.waitUntilReady()
                try Task.checkCancellation()
                // A record write queued earlier (a download requested a moment ago) must land before this
                // transaction, or it would put back the record the transaction removes.
                await self.waitForRecordWrites()
                // The store removes the record only with a file to describe; a download still in flight keeps it.
                // Asked here, after earlier queued work has published, not when the delete was requested.
                let hadFile = fallback != nil || self.downloadedFiles[guid] != nil
                try await self.sourceMetadataStore.deleteDownload(guid: guid, fileURL: fallback)
                self.downloadedFiles.removeValue(forKey: guid)
                self.fileSizes.removeValue(forKey: guid)
                if hadFile { self.records.removeValue(forKey: guid) }
                self.advanceSettledSourceRevision()
                self.playedDates.removeValue(forKey: guid)
                self.playedDatePolicies.removeValue(forKey: guid)
                self.playedDatesChangedByDeletes = true
                self.mutationFailures.removeValue(forKey: guid)
                self.logger.info("Deleted download after source transaction settled")
            } catch {
                self.mutationFailures[guid] = "Download deletion failed."
                self.failedDeletes.insert(guid)
                self.logger.error("Download deletion failed; playback and played-date policy retained")
            }
            self.queuedDeleteGuids.remove(guid)
            self.pendingDeletes -= 1
            // A pause waits for room, and a delete (or an eviction) may have made it: the footer must not outlive
            // it. Keyed on deletes only, so unrelated mutations (another episode finalizing) can't hold it up, and
            // on success and failure alike. Once per batch, from the last delete to end, so Delete All is not
            // re-planned once per file. A re-plan that deletes in turn ends in the same single re-plan, and a pause
            // means no candidates were left. The deletes that failed are left alone by it: planning them again would
            // fail them again, and each failure would start another re-plan.
            if self.pendingDeletes == 0 {
                // One played-dates write for the batch too: each delete rewrote the whole file, so Delete All was
                // quadratic in the downloads.
                if self.playedDatesChangedByDeletes {
                    self.playedDatesChangedByDeletes = false
                    self.savePlayedDates()
                }
                let failed = self.failedDeletes
                self.failedDeletes.removeAll()
                if self.autoDownloadsPausedForStorage { self.enforceStorageLimit(keeping: failed) }
            }
        }
    }

    func isDownloaded(_ guid: String) -> Bool {
        downloadedFiles[guid] != nil
    }

    private func advanceSettledSourceRevision() {
        settledDownloadRevision &+= 1
        settledSourceRevision &+= 1
    }
    
    func localUrl(for guid: String) -> URL? {
        downloadedFiles[guid]
    }

    // MARK: - Records

    /// The record for `guid`, if any.
    func record(for guid: String) -> DownloadRecord? { records[guid] }

    /// Stores `record` as given.
    ///
    /// The mirror changes at once, so a new download's row has its title before the file write lands. The store
    /// write follows on one ordered chain, after the manager is ready. It is not a source mutation: it never goes
    /// through `enqueueMutation`, never calls `onSourceMutationWillBegin/DidSettle`, and never moves
    /// `settledSourceRevision`.
    func setRecord(_ record: DownloadRecord) { setRecords([record]) }

    /// Stores several records with one store call.
    func setRecords(_ newRecords: [DownloadRecord]) {
        guard !newRecords.isEmpty else { return }
        for record in newRecords {
            records[record.guid] = record
            recordsRemovedBeforeReady.remove(record.guid)
        }
        chainRecordWrite { store in try await store.upsertRecords(newRecords) }
    }

    /// Forgets `guid`'s record. Asks the store even when the mirror has no row: before readiness the mirror has
    /// not loaded the disk copy yet.
    func removeRecord(guid: String) {
        records.removeValue(forKey: guid)
        if !isReady { recordsRemovedBeforeReady.insert(guid) }
        chainRecordWrite { store in try await store.removeRecords(guids: [guid]) }
    }

    /// Remembers that the episode of an in-flight download was played, so its cleanup policy applies when the file
    /// lands (`onPlayedEpisodeLanded`). A no-op when `guid` has no transfer in flight or no record to keep the
    /// note on: a file already on disk is cleaned up at the play itself (`PodcastManager.handleDownloadCleanup`).
    func notePlayedBeforeLanding(guid: String) {
        guard activeDownloads[guid] != nil, var record = records[guid], !record.playedBeforeLanding else { return }
        record.playedBeforeLanding = true
        setRecord(record)
        logger.info("Episode played while its download is in flight: \(guid)")
    }

    /// Returns once every record write made so far has reached the file. Tests await it before reading the file.
    func waitForRecordWrites() async { await recordWriteTail?.value }

    private func chainRecordWrite(_ write: @escaping @Sendable (DownloadSourceMetadataStore) async throws -> Void) {
        let previous = recordWriteTail
        recordWriteTail = Task {
            await previous?.value
            // Records are independent of launch repair, so a failed repair does not stop them.
            _ = try? await self.waitUntilReady()
            do { try await write(self.sourceMetadataStore) }
            catch { self.logger.error("Download record write failed: \(error.localizedDescription)") }
        }
    }
    
    /// Names downloads that have no record yet: from queue snapshots first, then from whatever `seeds` finds in the
    /// store. Never overwrites a record.
    ///
    /// Waits for readiness first: `downloadedFiles` is only the real set of downloads once launch repair has settled.
    /// All the records it finds go to the store in one call.
    func backfillRecords(queueItems: [QueueItem],
                         seeds: @Sendable ([String]) async -> [String: DownloadRecord]) async {
        // Run, even when there was nothing to name: `recordsBackfilled` gates Delete Unknown Files.
        defer { recordsBackfilled = true }
        _ = try? await waitUntilReady()
        var missing = Set(downloadedFiles.keys).subtracting(records.keys)
        guard !missing.isEmpty else { return }
        var found: [DownloadRecord] = []
        for item in queueItems where missing.contains(item.id) {
            found.append(DownloadRecord(queueItem: item))
            missing.remove(item.id)
        }
        if !missing.isEmpty {
            let fromStore = await seeds(missing.sorted())
            for guid in missing.sorted() {
                if let record = fromStore[guid] { found.append(record) }
            }
        }
        // `seeds` suspended: a download may have been deleted, or a record set, in the meantime.
        let fresh = found.filter { downloadedFiles[$0.guid] != nil && records[$0.guid] == nil }
        guard !fresh.isEmpty else { return }
        setRecords(fresh)
        logger.info("Backfilled \(fresh.count) download record(s)")
    }

    // MARK: - Controls

    /// Where partial downloads wait. Hidden, so launch repair neither lists nor adopts it.
    private var resumeDirectory: URL { downloadsDirectory.appendingPathComponent(".download-resume", isDirectory: true) }

    private func resumeDataURL(for guid: String) -> URL {
        resumeDirectory.appendingPathComponent("\(safeFilePrefix(for: guid)).resumedata")
    }

    /// Whether a paused or failed download has saved partial data to resume from.
    func hasResumeData(for guid: String) -> Bool { fileManager.fileExists(atPath: resumeDataURL(for: guid).path) }

    private func saveResumeData(_ data: Data, for guid: String) {
        do {
            try fileManager.createDirectory(at: resumeDirectory, withIntermediateDirectories: true)
            try data.write(to: resumeDataURL(for: guid), options: .atomic)
        } catch {
            logger.error("Could not save resume data for \(guid): \(error.localizedDescription)")
        }
    }

    private func readResumeData(for guid: String) -> Data? { try? Data(contentsOf: resumeDataURL(for: guid)) }

    /// Removes the saved partial data, and a finished download kept for Retry.
    private func removeResumeData(for guid: String) {
        try? fileManager.removeItem(at: resumeDataURL(for: guid))
        try? fileManager.removeItem(at: keptDownloadURL(for: guid))
    }

    /// A finished download whose commit kept failing, waiting for Retry beside the resume data.
    private func keptDownloadURL(for guid: String) -> URL {
        resumeDirectory.appendingPathComponent("\(safeFilePrefix(for: guid)).finished")
    }

    /// Moves a finished download out of the staged names launch repair sweeps, to wait for Retry.
    private func keepFinishedDownload(_ staged: URL, guid: String) {
        let kept = keptDownloadURL(for: guid)
        do {
            try fileManager.createDirectory(at: resumeDirectory, withIntermediateDirectories: true)
            if fileManager.fileExists(atPath: kept.path) { try fileManager.removeItem(at: kept) }
            try fileManager.moveItem(at: staged, to: kept)
            logger.info("Kept a finished download that could not be saved, for Retry: \(guid)")
        } catch {
            logger.error("Could not keep a finished download for Retry: \(error.localizedDescription)")
        }
    }

    /// Commits `record`'s kept finished download instead of downloading it again. False when there is none, or it
    /// cannot be staged, and the download starts over as before.
    private func commitKeptDownload(_ record: DownloadRecord) -> Bool {
        let guid = record.guid
        if let completed = completedTransfers[guid] {
            resumeCompletedTransfer(completed)
            return true
        }
        let kept = keptDownloadURL(for: guid)
        guard fileManager.fileExists(atPath: kept.path),
              let requestURL = downloadURL(for: record.audioUrl, privacyMode: record.privacyMode) else { return false }
        let staged = sourceMetadataStore.newStagedURL()
        do {
            try fileManager.moveItem(at: kept, to: staged)
        } catch {
            logger.error("Could not stage a kept download for \(guid): \(error.localizedDescription)")
            return false
        }
        let token = UUID()
        transferTokens[guid] = token
        activeDownloads[guid]?.status = .downloading
        activeDownloads[guid]?.failure = nil
        // Released by the finalization, as for a delivered transfer.
        let sessionIdentifier = Self.sessionIdentifier(for: record.sessionKind)
        pendingFinalizations[sessionIdentifier, default: 0] += 1
        transferHandles[guid] = enqueueFinalization(context: sourceContext(for: record), token: token, staged: staged,
                                                    responseStatus: nil, requestURL: requestURL,
                                                    sessionIdentifier: sessionIdentifier)
        logger.info("Saving a kept download again: \(guid)")
        return true
    }

    /// The source context for starting `record`'s download again. A GUID that already has a file can
    /// only be a replacement.
    private func sourceContext(for record: DownloadRecord) -> DownloadTaskSourceContext {
        DownloadTaskSourceContext(guid: record.guid, podcastURL: record.podcastUrl.isEmpty ? nil : record.podcastUrl,
                                  originalAudioURL: record.audioUrl, isUserRequestedReplacement: isDownloaded(record.guid))
    }

    private func registerTransfer(guid: String, token: UUID, taskIdentifier: Int) {
        transferTokens[guid] = token
        backgroundTasks[guid] = taskIdentifier
        backgroundTokens[taskIdentifier] = token
    }

    /// Whether `pause(guid:)` would act now. A row appears the moment a download is requested, but its
    /// background task is created a turn later (at launch, only once repair has finished), and a task
    /// that doesn't exist can't be cancelled for resume data. Foreground (protected-feed) downloads
    /// cannot pause, and neither can a transfer replacing a file that is already on disk. Once the file has
    /// arrived the task is finished and a finalization holds the transfer (`transferHandles`): pausing then
    /// would retire the token and throw the finished file away.
    func canPause(guid: String) -> Bool {
        _ = transferStateRevision   // observed: the unobserved inputs below announce their changes through it
        guard let download = activeDownloads[guid] else { return false }
        return download.status == .downloading && !download.isProtected && !isDownloaded(guid)
            && !pausingGuids.contains(guid) && records[guid] != nil && backgroundTasks[guid] != nil
            && transferHandles[guid] == nil
    }

    /// Pauses a background download, keeping its partial data. A no-op when `canPause(guid:)` is false.
    func pause(guid: String) async {
        guard canPause(guid: guid), let download = activeDownloads[guid], var record = records[guid] else {
            logger.debug("Pause ignored for \(guid): no pausable background transfer")
            return
        }
        if let receipt = acceptedRequestReceipts[guid] {
            guard let terminalToken = receipt.payload.context.transferID else { return }
            beginAcceptedTerminal(terminalToken)
            defer { endAcceptedTerminal(terminalToken) }
            var paused = record
            paused.isPaused = true
            paused.failure = nil
            do {
                guard let settled = try await sourceMetadataStore.settleAcceptedRequest(receipt, record: paused),
                      activeDownloads[guid]?.id == download.id,
                      transferTokens[guid] == receipt.payload.context.transferID else { return }
                record = settled
                clearAcceptedRequestReceipt(receipt)
            } catch {
                logger.error("Could not durably pause accepted download: \(error.localizedDescription)")
                return
            }
        }
        // Retire the task BEFORE cancelling it, exactly as `cancelDownload` does. URLSession delivers the
        // cancellation to `didCompleteWithError`; with the task still registered `acceptsCallback` would
        // take it and `failTransfer` would mark this download Failed.
        transferTokens.removeValue(forKey: guid)
        transferHandles.removeValue(forKey: guid)?.cancel()
        guard let taskIdentifier = retireBackgroundTask(guid: guid) else { return }
        // The row and the record flip now: the control answers at once, a second tap is a no-op, and a
        // relaunch during the cancel still finds a paused record (Resume starts over if no data landed).
        activeDownloads[guid]?.status = .paused
        record.isPaused = true
        setRecord(record)
        pausingGuids.insert(guid)
        let pausedRowID = download.id
        let data = await transport.cancelProducingResumeData(taskIdentifier: taskIdentifier)
        pausingGuids.remove(guid)
        // Cancelled (or removed) while the data was coming back: keep nothing.
        guard activeDownloads[guid]?.id == pausedRowID else { return }
        if let data { saveResumeData(data, for: guid) }
        logger.info("Paused download \(guid)")
    }

    /// Resumes a paused download on its own session, from its saved data; starts it over if there is none.
    func resume(guid: String) {
        guard activeDownloads[guid]?.status == .paused, !pausingGuids.contains(guid),
              transferTokens[guid] == nil, var record = records[guid] else { return }
        record.isPaused = false
        record.failure = nil
        setRecord(record)
        restart(record)
    }

    /// Tries a failed download again, from its partial data when there is some.
    func retry(guid: String) {
        guard activeDownloads[guid]?.status == .failed, transferTokens[guid] == nil,
              var record = records[guid] else { return }
        record.failure = nil
        setRecord(record)
        // Explicit Retry supersedes an accepted terminal decision whose owner write could not finish.
        // The new transfer obtains fresh authority; the old receipt must not gate its later controls.
        acceptedRequestReceipts.removeValue(forKey: guid)
        restart(record)
    }

    /// Forgets a failed download: its row, any saved data, and its record unless a file is on disk.
    /// Also drops a transfer token or task a mis-delivered completion may have left behind the Failed row,
    /// so no path can strand one: a dead token would refuse Retry and every later Download.
    func removeFailed(guid: String) {
        guard activeDownloads[guid]?.status == .failed, invalidateCompletedTransfer(guid: guid) else { return }
        transferTokens.removeValue(forKey: guid)
        transferHandles.removeValue(forKey: guid)?.cancel()
        if let taskIdentifier = retireBackgroundTask(guid: guid) {
            transport.cancel(taskIdentifier: taskIdentifier)
        }
        activeDownloads.removeValue(forKey: guid)
        removeResumeData(for: guid)
        removeRecordUnlessDownloaded(guid: guid)
    }

    /// Starts a waiting download now, over cellular if need be. Never asks.
    func downloadNow(guid: String) async {
        guard let task = activeDownloads[guid], task.status == .downloading || task.status == .waitingForWiFi,
              var record = records[guid] else { return }
        if task.isProtected {
            // Held as a pending entry: let it go, and start it.
            guard let entry = pendingProtectedDownloads[guid] else { return }
            if let receipt = acceptedRequestReceipts[guid], !receipt.payload.download.cellularAllowed {
                do {
                    let permitted = try await sourceMetadataStore.permitCellularForAcceptedRequest(receipt)
                    try Task.checkCancellation()
                    guard activeDownloads[guid]?.id == task.id,
                          pendingProtectedDownloads[guid] == entry,
                          acceptedRequestReceipts[guid] == receipt,
                          !isLocallyRetired(guid: guid, transferID: receipt.payload.context.transferID) else { return }
                    acceptedRequestReceipts[guid] = permitted
                } catch {
                    logger.error("Could not persist Download Now permission: \(error.localizedDescription)")
                    return
                }
            }
            record.cellularAllowed = true
            setRecord(record)
            persistPendingProtectedDownload(guid: guid, entry: PendingProtectedDownload(
                audioUrl: entry.audioUrl, podcastUrl: entry.podcastUrl, privacyMode: entry.privacyMode,
                cellularAllowed: true, isUserRequestedReplacement: entry.isUserRequestedReplacement))
            if let decision = resumePendingProtectedDownloads() {
                await withTaskCancellationHandler { await decision.value }
                    onCancel: { decision.cancel() }
            }
            return
        }
        // Only a registered task on the Wi-Fi-only session can move. A row appears a turn before its task
        // exists (`canPause` has the same rule), and then there is nothing to cancel yet.
        guard task.session == .wifiOnly, !pausingGuids.contains(guid), backgroundTasks[guid] != nil else { return }
        record.cellularAllowed = true
        setRecord(record)
        // Retire the task BEFORE cancelling it, as `pause` does: URLSession delivers the cancellation to
        // `didCompleteWithError`, and a task still registered would have it read as a failure.
        transferTokens.removeValue(forKey: guid)
        transferHandles.removeValue(forKey: guid)?.cancel()
        guard let taskIdentifier = retireBackgroundTask(guid: guid) else { return }
        pausingGuids.insert(guid)
        let data = await transport.cancelProducingResumeData(taskIdentifier: taskIdentifier)
        pausingGuids.remove(guid)
        // Cancelled (or removed) while the data was coming back: start nothing.
        guard activeDownloads[guid]?.id == task.id else { return }
        if let data { saveResumeData(data, for: guid) }
        restart(records[guid] ?? record)   // the record now names the any-network session
        logger.info("Download Now for \(guid)")
    }

    /// Starts `record`'s download again on its own session. A finished download kept for Retry goes first, then saved
    /// partial data; with neither, or if the transport refuses the data, the download starts from the beginning with
    /// a fresh token.
    private func restart(_ record: DownloadRecord) {
        let guid = record.guid
        if commitKeptDownload(record) { return }
        if let data = readResumeData(for: guid) {
            let session = record.sessionKind
            let token = UUID()
            var context = sourceContext(for: record)
            context.transferID = token
            let resumedContext = context
            transferTokens[guid] = token
            activeDownloads[guid]?.status = .downloading
            activeDownloads[guid]?.failure = nil
            activeDownloads[guid]?.session = session
            let operationID = UUID()
            let operation = Task {
                defer {
                    ownedTasks.removeValue(forKey: operationID)
                    if transferTokens[guid] == token { transferHandles.removeValue(forKey: guid) }
                }
                do {
                    _ = try await sourceMetadataStore.acceptTransfer(guid: guid, id: token)
                    try Task.checkCancellation()
                    guard transferTokens[guid] == token else { throw CancellationError() }
                    admitAfterRetirement(guid: guid, token: token)
                    let taskIdentifier = try transport.resume(context: resumedContext, resumeData: data, session: session)
                    registerTransfer(guid: guid, token: token, taskIdentifier: taskIdentifier)
                    removeResumeData(for: guid)
                    logger.info("Resumed download \(guid) from saved data")
                } catch {
                    guard transferTokens[guid] == token, !Task.isCancelled else { return }
                    transferTokens.removeValue(forKey: guid)
                    logger.error("Saved data for \(guid) was refused: \(error.localizedDescription) — starting over")
                    removeResumeData(for: guid)
                    startDownload(context: sourceContext(for: record), audioUrl: record.audioUrl, authHeaders: nil,
                        privacyMode: record.privacyMode, cellularAllowed: record.cellularAllowed, isRestart: true)
                }
            }
            transferHandles[guid] = operation
            ownedTasks[operationID] = operation
            return
        }
        removeResumeData(for: guid)
        startDownload(context: sourceContext(for: record), audioUrl: record.audioUrl, authHeaders: nil,
                      privacyMode: record.privacyMode, cellularAllowed: record.cellularAllowed, isRestart: true)
    }

    /// A settled receipt may have gained cellular permission during its await. Clear that same
    /// transfer's cache, while a new UUID/generation remains independently owned.
    @discardableResult
    private func clearAcceptedRequestReceipt(_ receipt: DownloadRequestReceipt) -> Bool {
        let guid = receipt.payload.context.guid
        guard let current = acceptedRequestReceipts[guid], current.generation == receipt.generation,
              current.payload.context == receipt.payload.context else { return false }
        acceptedRequestReceipts.removeValue(forKey: guid)
        return true
    }

    private func beginAcceptedTerminal(_ token: UUID) {
        acceptedTerminalOperations[token, default: 0] += 1
    }

    private func endAcceptedTerminal(_ token: UUID) {
        if let count = acceptedTerminalOperations[token], count > 1 {
            acceptedTerminalOperations[token] = count - 1
        } else { acceptedTerminalOperations.removeValue(forKey: token) }
    }

    private func acceptedTerminalIsInFlight(_ context: DownloadTaskSourceContext) -> Bool {
        guard let token = context.transferID else { return false }
        return acceptedTerminalOperations[token] != nil
    }

    private func acceptedOriginIsAuthorized(_ receipt: DownloadRequestReceipt) -> Bool {
        guard let origin = receipt.payload.origin else { return true }
        return acceptedDownloadOriginIsAuthorized(origin)
    }

    /// Read request authority after live-task enumeration. Every awaited read is checked again against
    /// local retirement; stale startup snapshots cannot recreate cancelled rows or overwrite a newer owner.
    private func restoreAcceptedRequestState(ownerKey: String? = nil) async -> [DownloadRequestReceipt] {
        do {
            let snapshots = try await sourceMetadataStore.requestRecoveryStates()
            var owed: [DownloadRequestReceipt] = []
            for snapshot in snapshots {
                try Task.checkCancellation()
                if let ownerKey, snapshot.receipt.payload.origin?.ownerKey != ownerKey { continue }
                let guid = snapshot.receipt.payload.context.guid
                guard !isLocallyRetired(guid: guid, transferID: snapshot.receipt.payload.context.transferID),
                      let current = try await sourceMetadataStore.requestRecoveryState(guid: guid),
                      current == snapshot, !isLocallyRetired(guid: guid, transferID: snapshot.receipt.payload.context.transferID) else { continue }
                if let terminal = current.settledRecord {
                    acceptedRequestReceipts.removeValue(forKey: guid)
                    if records[guid] != terminal { setRecord(terminal) }
                    continue
                }
                let receipt = current.receipt
                acceptedRequestReceipts[guid] = receipt
                // A persisted explicit pause/failure from an earlier process wins over pending replay.
                // Commit that decision to request authority before relying on it as settled work.
                if let historical = records[guid], historical.podcastUrl == receipt.payload.download.podcastUrl,
                   historical.audioUrl == receipt.payload.download.audioUrl,
                   historical.isPaused || historical.failure != nil {
                    if let settled = try await sourceMetadataStore.settleAcceptedRequest(receipt, record: historical),
                       !isLocallyRetired(guid: guid, transferID: receipt.payload.context.transferID), clearAcceptedRequestReceipt(receipt) {
                        if records[guid] != settled { setRecord(settled) }
                    }
                    continue
                }
                if records[guid] == nil { setRecord(receipt.payload.download) }
                owed.append(receipt)
            }
            return owed
        } catch {
            logger.error("Accepted download recovery remains pending: \(error.localizedDescription)")
            return []
        }
    }

    /// A profile that returns can resume its persisted automatic requests
    /// without waiting for the next launch. Reuse the existing replay checks,
    /// which recognize an already running transfer by its original token.
    func resumeAuthorizedAcceptedRequests(ownerKey: String) async {
        do {
            try await waitUntilReady()
            await rehydrationTask?.value
            try Task.checkCancellation()
            let owed = await restoreAcceptedRequestState(ownerKey: ownerKey)
            for receipt in owed {
                try Task.checkCancellation()
                await replayAcceptedRequest(receipt)
            }
        } catch {
            logger.debug("Accepted download replay remains deferred")
        }
    }

    private func replayAcceptedRequest(_ receipt: DownloadRequestReceipt) async {
        let payload = receipt.payload
        let guid = payload.context.guid
        guard !Task.isCancelled, !isLocallyRetired(guid: guid, transferID: receipt.payload.context.transferID), acceptedOriginIsAuthorized(receipt),
              !acceptedTerminalIsInFlight(payload.context) else { return }
        do {
            guard try await sourceMetadataStore.acceptedRequest(guid: guid) == receipt,
                  !Task.isCancelled, !isLocallyRetired(guid: guid, transferID: receipt.payload.context.transferID), acceptedOriginIsAuthorized(receipt),
                  !acceptedTerminalIsInFlight(payload.context) else { return }
            acceptedRequestReceipts[guid] = receipt
            if let local = downloadedFiles[guid], !payload.context.isUserRequestedReplacement {
                let identity = try await sourceMetadataStore.verifiedIdentity(guid: guid, fileURL: local)
                guard !Task.isCancelled, !isLocallyRetired(guid: guid, transferID: receipt.payload.context.transferID), acceptedOriginIsAuthorized(receipt),
                      downloadedFiles[guid] == local, identity?.podcastURL == payload.context.podcastURL,
                      identity?.originalAudioURL == payload.context.originalAudioURL else { return }
                var terminal = records[guid] ?? payload.download
                terminal.failure = nil
                terminal.isPaused = false
                terminal.playedBeforeLanding = false
                if let settled = try await sourceMetadataStore.settleAcceptedRequest(receipt, record: terminal),
                   !isLocallyRetired(guid: guid, transferID: receipt.payload.context.transferID), clearAcceptedRequestReceipt(receipt) {
                    setRecord(settled)
                    if transferTokens[guid] == nil { activeDownloads.removeValue(forKey: guid) }
                }
                return
            }
            // Retained bytes (including exhausted finalization) and an existing live task take precedence.
            guard completedTransfers[guid] == nil, transferTokens[guid] == nil,
                  records[guid]?.isPaused != true, records[guid]?.failure == nil else { return }
            let headers: [String: String]
            if payload.requiresCredentials {
                guard let feed = payload.context.podcastURL, !feed.isEmpty else { return }
                let header = authHeaderResolver(feed)
                if mustWaitForWiFi(cellularAllowed: payload.download.cellularAllowed) || header == nil {
                    persistPendingProtectedDownload(guid: guid, entry: PendingProtectedDownload(
                        audioUrl: payload.download.audioUrl, podcastUrl: feed, privacyMode: payload.download.privacyMode,
                        cellularAllowed: payload.download.cellularAllowed,
                        isUserRequestedReplacement: payload.context.isUserRequestedReplacement))
                    activeDownloads[guid] = DownloadTask(guid: guid, url: payload.download.audioUrl,
                        progress: 0, status: .waitingForWiFi, isProtected: true)
                    return
                }
                guard let header else { return }
                headers = ["Authorization": header]
            } else { headers = [:] }
            startDownload(context: payload.context, audioUrl: payload.download.audioUrl, authHeaders: headers,
                privacyMode: payload.download.privacyMode, cellularAllowed: payload.download.cellularAllowed,
                acceptedReceipt: receipt, resolvedHeaders: headers, releaseAcceptedWait: true)
        } catch {
            logger.error("Accepted download replay remains pending: \(error.localizedDescription)")
        }
    }

    /// Rebuilds the in-flight state after a launch from the records, the transport's live tasks and the
    /// saved resume data, then decides the requests held until now. Runs once the manager is ready, so records
    /// are loaded and repair has settled; safe to call again, because it skips any GUID that already holds a
    /// transfer token (a delegate callback may have reached the manager first) or already has a row.
    ///
    /// A second live task for a GUID that already has a registered one is a stray (a duplicate an older build
    /// left behind): it is retired, then cancelled, so no callback for it is accepted and the app never
    /// shows or finishes two transfers for one episode.
    func rehydrate() async {
        guard isReady else { return }
        let reported = await transport.allTasks()
        let owedRequests = await restoreAcceptedRequestState()
        let recordGuids = records.keys.filter { downloadedFiles[$0] == nil }
        var durablyRetired: Set<String> = []
        for offset in stride(from: 0, to: recordGuids.count, by: 100) {
            let batch = Array(recordGuids[offset..<min(offset + 100, recordGuids.count)])
            durablyRetired.formUnion(await sourceMetadataStore.retiredTransferGuids(in: batch))
        }
        // Validate persistent UUIDs off-main, then register the resulting snapshot in one actor turn.
        // Cancellation can run during any validation await, so filter retired intents again at the end.
        var candidates: [DownloadTransportTask] = []
        for task in reported {
            let owned = (try? await sourceMetadataStore.acceptsRestoredLiveTransfer(task.context)) == true
            guard owned, !isLocallyRetired(guid: task.context.guid, transferID: task.context.transferID),
                  !retiredBackgroundTasks.contains(task.taskIdentifier) else {
                retiredBackgroundTasks.insert(task.taskIdentifier)
                transport.cancel(taskIdentifier: task.taskIdentifier)
                continue
            }
            guard !acceptedTerminalIsInFlight(task.context) else { continue }
            candidates.append(task)
        }
        let live = candidates.filter {
            !isLocallyRetired(guid: $0.context.guid, transferID: $0.context.transferID) && !retiredBackgroundTasks.contains($0.taskIdentifier)
                && !acceptedTerminalIsInFlight($0.context)
        }
        // Keep historical records readable, including the intentional no-file delete policy, but do
        // not turn them back into transfer rows after retirement. Recheck local intent after all awaits.
        let rehydratableRecords = records.filter {
            !durablyRetired.contains($0.key) && !retiredTransferGuids.contains($0.key)
        }
        let rebuilt = DownloadRehydration.tasks(
            records: rehydratableRecords, transportTasks: live,
            downloadedGuids: Set(downloadedFiles.keys),
            resumeDataGuids: Set(records.keys.filter { downloadedFiles[$0] == nil && hasResumeData(for: $0) }),
            pendingProtectedGuids: Set(pendingProtectedDownloads.keys))
        for task in live {
            // Earlier candidates may have awaited other GUIDs. Re-read durable liveness at this task's
            // registration boundary, then check local terminal work again without another suspension.
            let stillLive = (try? await sourceMetadataStore.acceptsRestoredLiveTransfer(task.context)) == true
            guard stillLive, !isLocallyRetired(guid: task.context.guid, transferID: task.context.transferID),
                  !retiredBackgroundTasks.contains(task.taskIdentifier) else {
                retiredBackgroundTasks.insert(task.taskIdentifier)
                transport.cancel(taskIdentifier: task.taskIdentifier)
                continue
            }
            guard !acceptedTerminalIsInFlight(task.context) else { continue }
            let guid = task.context.guid
            if let registered = backgroundTasks[guid], registered != task.taskIdentifier {
                retiredBackgroundTasks.insert(task.taskIdentifier)   // retire first: a late callback must not be accepted
                transport.cancel(taskIdentifier: task.taskIdentifier)
                logger.error("Cancelled a second live task for \(guid)")
                continue
            }
            guard transferTokens[guid] == nil, let row = rebuilt[guid], row.status == .downloading else { continue }
            registerTransfer(guid: guid, token: task.context.transferID ?? UUID(), taskIdentifier: task.taskIdentifier)
            activeDownloads[guid] = row
        }
        for (guid, row) in rebuilt where row.status != .downloading
            && !retiredTransferGuids.contains(guid)
            && activeDownloads[guid] == nil && transferTokens[guid] == nil {
            activeDownloads[guid] = row
        }
        for receipt in owedRequests { await replayAcceptedRequest(receipt) }
        // eventLatches is deliberately left alone: a long-running task must not hold the
        // system's completion handler for a background launch that is only delivering other events.
        hasRehydrated = true
        let held = heldRequests
        heldRequests.removeAll()
        for decide in held { decide(self) }
    }

    // MARK: - Filename Safety
    
    /// Convert a GUID (which may be a URL or contain filesystem-unsafe chars)
    /// to a safe, fixed-length filename prefix using SHA256.
    private func safeFilePrefix(for guid: String) -> String {
        let hash = SHA256.hash(data: Data(guid.utf8))
        return hash.prefix(16).map { String(format: "%02x", $0) }.joined()
    }
    
    // MARK: - Pending Protected Downloads

    private func readPendingProtectedDownloadsFromDisk() -> [String: PendingProtectedDownload] {
        guard let data = try? Data(contentsOf: pendingProtectedDownloadsURL) else { return [:] }
        guard let decoded = try? JSONDecoder().decode([String: PendingProtectedDownload].self, from: data) else {
            preserveUndecodable(data, kind: "pending")
            logger.error("Could not decode \(self.pendingProtectedDownloadsURL.lastPathComponent); held protected downloads start empty")
            return [:]
        }
        return decoded
    }

    /// Keep a copy of a state file that can't be decoded before the next save replaces it, as the manifest does.
    /// Content-addressed, so a file read many times is copied once. The `.download-corrupt-` prefix is outside the
    /// store's abandoned-work sweep.
    private func preserveUndecodable(_ data: Data, kind: String) {
        let digest = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
        let evidence = downloadsDirectory.appendingPathComponent(".download-corrupt-\(kind)-\(digest).json")
        guard !FileManager.default.fileExists(atPath: evidence.path) else { return }
        do {
            try data.write(to: evidence, options: .atomic)
            logger.error("Kept an undecodable state file as \(evidence.lastPathComponent, privacy: .public)")
        } catch {
            logger.error("Could not keep an undecodable state file: \(error.localizedDescription)")
        }
        // A copy can hold a private feed's tokenized URL: keep only the newest few of this kind.
        let prefix = ".download-corrupt-\(kind)-"
        let copies = ((try? FileManager.default.contentsOfDirectory(at: downloadsDirectory,
            includingPropertiesForKeys: [.contentModificationDateKey])) ?? [])
            .filter { $0.lastPathComponent.hasPrefix(prefix) }
            .map { ($0, (try? $0.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast) }
            .sorted { $0.1 > $1.1 }
        for (old, _) in copies.dropFirst(3) { try? FileManager.default.removeItem(at: old) }
    }

    private func writePendingProtectedDownloadsToDisk(_ dict: [String: PendingProtectedDownload]) {
        guard let data = try? JSONEncoder().encode(dict) else { return }
        try? data.write(to: pendingProtectedDownloadsURL, options: .atomic)
    }

    private func loadPendingProtectedDownloads() {
        pendingProtectedDownloads = readPendingProtectedDownloadsFromDisk()
    }

    /// Record (or update) one guid's pending entry, merging against whatever
    /// is currently on disk rather than blindly overwriting with this
    /// instance's own in-memory copy. In production exactly one
    /// `DownloadManager` is ever alive, so this distinction is moot there —
    /// but it matters wherever more than one instance can exist against the
    /// same on-disk state (tests construct several in one process to
    /// simulate a relaunch), where a stale full-dict overwrite from an older
    /// instance would otherwise erase an entry a newer one just wrote.
    private func persistPendingProtectedDownload(guid: String, entry: PendingProtectedDownload) {
        pendingProtectedDownloads[guid] = entry
        var onDisk = readPendingProtectedDownloadsFromDisk()
        onDisk[guid] = entry
        writePendingProtectedDownloadsToDisk(onDisk)
    }

    /// Drop a guid's pending entry (a definitive outcome — success or a
    /// surfaced failure — reached while this process was alive), merging the
    /// removal against the current on-disk state for the same reason as
    /// `persistPendingProtectedDownload`. A no-op, and no disk I/O, for a
    /// guid that was never pending (the common public-feed path).
    private func clearPendingProtectedDownload(guid: String) {
        guard pendingProtectedDownloads.removeValue(forKey: guid) != nil else { return }
        var onDisk = readPendingProtectedDownloadsFromDisk()
        onDisk.removeValue(forKey: guid)
        writePendingProtectedDownloadsToDisk(onDisk)
    }

    /// Re-attempt protected-feed downloads that were still in flight when the
    /// app was last terminated. Call after construction and again each time
    /// the app comes to the front — the live `authHeaderResolver` (defaults to
    /// the Keychain) is consulted at call time, not baked in at `init()`, so
    /// tests can inject one first.
    ///
    /// An entry that may not use cellular (`cellularAllowed == false`) stays held
    /// as a `.waitingForWiFi` row until the network allows it, and an entry whose
    /// download is running in this process is left alone: its entry is what a
    /// crash resumes from.
    ///
    /// A pending entry surviving to this point means the process died before
    /// `downloadEpisode`'s foreground `Task` reached either
    /// `handleDownloadCompleted` or its `catch` — both branches clear the
    /// entry, so nothing here can distinguish "still downloading" from
    /// "finished right after the file's last known state was persisted"
    /// except by checking what actually exists on disk (`isDownloaded`).
    ///
    /// If the header can't be resolved right now (e.g. the Keychain isn't
    /// unlocked yet after a reboot), the entry is left pending rather than
    /// marked failed — resumption is retried on every launch until it either
    /// succeeds or surfaces a real failure.
    /// The returned task covers readiness, authority checks and the resume/cleanup decision, never
    /// the network transfer. Fire-and-forget launch callers may discard it; async controls can join it.
    @discardableResult
    func resumePendingProtectedDownloads() -> Task<Void, Never>? {
        guard !pendingProtectedDownloads.isEmpty else { return nil }
        let operationID = UUID()
        let operation = Task {
            defer { ownedTasks.removeValue(forKey: operationID) }
            do {
                try await waitUntilReady()
                await rehydrationTask?.value
                try Task.checkCancellation()
                await resumePendingProtectedDownloadsOwned()
            } catch {
                logger.debug("Pending protected resume remains deferred: \(error.localizedDescription)")
            }
        }
        ownedTasks[operationID] = operation
        return operation
    }

    private func resumePendingProtectedDownloadsOwned() async {
        for (guid, entry) in pendingProtectedDownloads {
            do {
                if let state = try await sourceMetadataStore.requestRecoveryState(guid: guid) {
                    if state.settledRecord == nil { await replayAcceptedRequest(state.receipt) }
                    continue
                }
            } catch {
                logger.error("Protected request authority is unavailable: \(error.localizedDescription)")
                continue
            }
            guard !Task.isCancelled, pendingProtectedDownloads[guid] == entry else { continue }
            if isDownloaded(guid) && !entry.isUserRequestedReplacement {
                // Completed before the crash — the entry is stale, and so is a held row made before the
                // manager knew the file was there.
                clearPendingProtectedDownload(guid: guid)
                if activeDownloads[guid]?.status == .waitingForWiFi { activeDownloads.removeValue(forKey: guid) }
                continue
            }
            if let active = activeDownloads[guid], active.status != .waitingForWiFi {
                // Running in this process: its entry is what a crash resumes from, and this also runs on every
                // foreground.
                continue
            }
            if mustWaitForWiFi(cellularAllowed: entry.cellularAllowed) {
                if activeDownloads[guid] == nil {
                    activeDownloads[guid] = DownloadTask(guid: guid, url: entry.audioUrl, progress: 0,
                                                         status: .waitingForWiFi, isProtected: true)
                }
                continue
            }

            guard let header = authHeaderResolver(entry.podcastUrl) else {
                logger.info("Pending protected download \(guid) has no Authorization header available yet — will retry next launch")
                continue
            }

            logger.info("Resuming protected-feed download after relaunch: \(guid)")
            startDownload(context: DownloadTaskSourceContext(guid: guid, podcastURL: entry.podcastUrl,
                originalAudioURL: entry.audioUrl, isUserRequestedReplacement: entry.isUserRequestedReplacement),
                audioUrl: entry.audioUrl, authHeaders: ["Authorization": header], privacyMode: entry.privacyMode,
                cellularAllowed: entry.cellularAllowed ?? true, isRestart: true)
        }
    }

    // MARK: - Played Date Tracking (for time-based cleanup)
    
    /// Dates when episodes were marked as played, for time-based cleanup.
    /// episodeGuid → date played
    var playedDates: [String: Date] = [:]

    /// The cleanup policy that was in force when each play was recorded.
    ///
    /// `cleanupExpiredDownloads` re-resolves the policy at *sweep* time, and that
    /// resolution can silently degrade: a per-podcast override only resolves while the
    /// podcast is still subscribed and a matching episode row still exists. Unsubscribe,
    /// or prune the row, and the guid falls through to the global default — which ships
    /// as `.oncePlayed`, i.e. delete now. The sweep site cannot tell that apart from the
    /// user deliberately switching to `.oncePlayed`, so the policy travels with the
    /// record and the sweep requires *both* windows to have elapsed.
    ///
    /// Empty for entries written before this shipped; those keep the old behaviour.
    private(set) var playedDatePolicies: [String: DownloadCleanupPolicy] = [:]

    private var playedDatesURL: URL {
        downloadsDirectory.appendingPathComponent("_played_dates.json")
    }

    /// Record that a downloaded episode has been played (for time-based cleanup).
    ///
    /// - Parameter policy: the cleanup policy in force for this episode right now.
    ///   Only the deferred policies ever reach here — `PodcastManager.handleDownloadCleanup`
    ///   deletes `.oncePlayed` immediately and records nothing.
    func markPlayed(guid: String, policy: DownloadCleanupPolicy? = nil) {
        guard downloadedFiles[guid] != nil else { return }
        playedDates[guid] = Date()
        if let policy { playedDatePolicies[guid] = policy }
        savePlayedDates()
        logger.info("Marked played date for download: \(guid) (policy: \(policy?.rawValue ?? "unrecorded"))")
    }
    
    /// The sweep requested before the manager was ready; the latest request wins.
    @ObservationIgnored private var deferredCleanup: (globalPolicy: DownloadCleanupPolicy,
                                                      podcastPolicies: [String: DownloadCleanupPolicy])?

    /// Delete downloads whose played date exceeds the retention period.
    /// - Parameters:
    ///   - globalPolicy: The global default cleanup policy.
    ///   - podcastPolicies: The policy that applies to each episode guid that has one beyond the global default, keyed
    ///     by guid: a subscribed show's per-podcast override, or the policy captured when its show was unsubscribed.
    ///     A guid missing here falls back to `globalPolicy`.
    func cleanupExpiredDownloads(globalPolicy: DownloadCleanupPolicy, podcastPolicies: [String: DownloadCleanupPolicy]) {
        // Played dates are loaded synchronously by `init`, but `downloadedFiles` is only filled once launch repair
        // has run. The sweep below reads "not downloaded" as "already removed" and forgets the retention clock, so
        // before readiness it would erase every clock and the downloads would never expire. The latest request
        // waits and runs when the manager is ready.
        guard isReady else {
            let alreadyWaiting = deferredCleanup != nil
            deferredCleanup = (globalPolicy, podcastPolicies)
            logger.debug("Download cleanup waits for launch repair")
            if !alreadyWaiting {
                whenReady { manager in
                    guard let request = manager.deferredCleanup else { return }
                    manager.deferredCleanup = nil
                    manager.cleanupExpiredDownloads(globalPolicy: request.globalPolicy,
                                                    podcastPolicies: request.podcastPolicies)
                }
            }
            return
        }
        let now = Date()
        var cleaned = 0
        
        for (guid, playedDate) in playedDates {
            guard downloadedFiles[guid] != nil else {
                // Download was already removed — clean up stale entry
                playedDates.removeValue(forKey: guid)
                playedDatePolicies.removeValue(forKey: guid)
                continue
            }

            // Delete only when EVERY applicable policy says delete — the one resolved
            // now, and (when we have it) the one in force when the play was recorded.
            // Taking the more conservative of the two is right in both directions: it
            // stops an override that no longer resolves from expiring a "keep for a
            // month" download, and it still lets a user who switches a podcast to
            // `.never` keep episodes that an older `.afterOneWeek` record would have
            // swept. Entries with no recorded policy behave exactly as before.
            let resolved = podcastPolicies[guid] ?? globalPolicy
            var shouldDelete = Self.retentionElapsed(policy: resolved, playedDate: playedDate, now: now)
            if shouldDelete, let recorded = playedDatePolicies[guid] {
                shouldDelete = Self.retentionElapsed(policy: recorded, playedDate: playedDate, now: now)
                if !shouldDelete {
                    logger.debug("Kept \(guid): resolved \(resolved.rawValue) would delete, recorded \(recorded.rawValue) has not elapsed")
                }
            }

            if shouldDelete {
                deleteDownload(guid: guid)
                cleaned += 1
            }
        }
        
        if cleaned > 0 {
            savePlayedDates()
            logger.info("Queued cleanup for \(cleaned) expired downloads")
        }
    }
    
    /// Whether a recorded play is old enough for `policy` to expire the download.
    static func retentionElapsed(policy: DownloadCleanupPolicy, playedDate: Date, now: Date) -> Bool {
        switch policy {
        case .oncePlayed: return true   // Should have been deleted immediately
        case .afterOneWeek: return now.timeIntervalSince(playedDate) >= 7 * 24 * 3600
        case .afterOneMonth: return now.timeIntervalSince(playedDate) >= 30 * 24 * 3600
        case .never: return false
        }
    }

    // MARK: - Played-date file format
    //
    // v1 (every shipped build): a flat `[String: Date]` written with `.iso8601` — and
    // read back with a stock `JSONDecoder`, which expects `.deferredToDate` (a Double).
    // The decode therefore always threw and `try?` discarded the file, so the map never
    // survived a launch and the deferred cleanup policies never worked at all.
    //
    // v2 adds the policy recorded at play time, and its presence is what makes the
    // migration one-shot: a file still in the v1 shape has never been readable, so every
    // date in it is older than the window meant to expire it. Loading those verbatim
    // would expire the user's whole download library on the first foreground after the
    // fix. v1 is therefore grace-stamped to `now` — the clock restarts rather than
    // firing — and rewritten as v2, which is never stamped again.

    private struct PlayedDateRecord: Codable {
        let date: Date
        let policy: DownloadCleanupPolicy?
    }

    private struct PlayedDatesFile: Codable {
        let version: Int
        let records: [String: PlayedDateRecord]
    }

    private static let playedDatesFormatVersion = 2

    private static func makeDecoder() -> JSONDecoder {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return decoder
    }

    func loadPlayedDates() {
        guard let data = try? Data(contentsOf: playedDatesURL) else { return }
        let decoder = Self.makeDecoder()

        if let file = try? decoder.decode(PlayedDatesFile.self, from: data) {
            playedDates = file.records.mapValues(\.date)
            playedDatePolicies = file.records.compactMapValues(\.policy)
            return
        }

        // v1 → grace-stamp and rewrite, so this branch runs at most once per install.
        guard let legacy = try? decoder.decode([String: Date].self, from: data) else {
            preserveUndecodable(data, kind: "played-dates")
            logger.error("Could not decode \(self.playedDatesURL.lastPathComponent) in any known format")
            return
        }
        let now = Date()
        playedDates = legacy.mapValues { _ in now }
        playedDatePolicies = [:]
        savePlayedDates()
        logger.info("Migrated \(legacy.count) legacy played dates; retention clocks restart from now")
    }

    /// How many times `savePlayedDates` wrote the file. For tests.
    @ObservationIgnored private(set) var playedDatesWriteCount = 0

    func savePlayedDates() {
        playedDatesWriteCount += 1
        let records = playedDates.reduce(into: [String: PlayedDateRecord]()) { acc, entry in
            acc[entry.key] = PlayedDateRecord(date: entry.value, policy: playedDatePolicies[entry.key])
        }
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        let file = PlayedDatesFile(version: Self.playedDatesFormatVersion, records: records)
        guard let data = try? encoder.encode(file) else { return }
        try? data.write(to: playedDatesURL, options: .atomic)
    }
    
    // MARK: - Storage limit

    /// Asks the app for what the limit needs, given the downloaded GUIDs. Nil until wired.
    @ObservationIgnored var storageContext: (@MainActor ([String]) -> DownloadStorageContext?)?
    /// True while the limit can't be met: automatic downloads skip, and Downloads says why.
    private(set) var autoDownloadsPausedForStorage = false
    /// Deletes enqueued and not yet ended, and the GUIDs among the ended ones that failed, since the last time none
    /// was pending. They decide when the limit is re-planned after a batch of deletes.
    @ObservationIgnored private var pendingDeletes = 0
    @ObservationIgnored private var failedDeletes: Set<String> = []
    /// A delete in the current batch removed played dates that the file still has.
    @ObservationIgnored private var playedDatesChangedByDeletes = false
    /// Episodes with a delete enqueued and not yet settled, so a repeat request is a no-op.
    @ObservationIgnored private var queuedDeleteGuids: Set<String> = []

    /// Deletes the oldest played downloads until the limit is met.
    ///
    /// Does nothing before the manager is ready: `downloadedFiles` is not the whole picture until startup
    /// repair has finished. Each eviction is `deleteDownload`, a store transaction like any delete, so the
    /// files are gone a moment after this returns. `deleteDownload` also clears the played date after its
    /// transaction settles, so nothing here touches `playedDates`.
    ///
    /// Cheap unless the downloads are over the limit. With the limit Off, or the downloads under it, this reads
    /// only the file sizes (none when Off), asks the app for no library facts, and clears a pause left behind.
    /// It runs when the app comes to the front, so being under the limit must stay nearly free.
    ///
    /// - Parameter keptGuids: downloads that must survive this call, whatever their state. The one that just finished:
    ///   a played episode the user fetched by hand is otherwise the first thing the limit would delete. And, for the
    ///   re-plan that follows a batch of deletes, the ones whose delete just failed: planning them again would fail
    ///   them again, forever.
    func enforceStorageLimit(keeping keptGuids: Set<String> = []) {
        guard isReady else { return }
        let guids = Array(downloadedFiles.keys)
        guard let context = storageContext?(guids) else { return }
        guard context.limitBytes > 0 else {
            updateAutoDownloadsPausedForStorage(false)
            return
        }
        let sizes = Dictionary(uniqueKeysWithValues: guids.map { ($0, fileSize(for: $0)) })
        guard sizes.values.reduce(0, +) > context.limitBytes else {
            updateAutoDownloadsPausedForStorage(false)
            return
        }
        let facts = context.loadFacts()
        let items = guids.map { guid -> DownloadStorageItem in
            let fact = facts[guid]
            let downloaded = downloadDate(for: guid)
            // A played date outlives the user marking the episode unplayed again; the library has the last word.
            let played: Date? = fact?.libraryUnplayed == true
                ? nil : playedDates[guid] ?? (fact?.libraryPlayed == true ? downloaded : nil)
            return DownloadStorageItem(
                guid: guid, sizeBytes: sizes[guid] ?? 0, playedDate: played, downloadDate: downloaded,
                isQueued: context.queuedGuids.contains(guid) || keptGuids.contains(guid),
                isPlaying: context.playingGuid == guid, policy: fact?.policy ?? .oncePlayed)
        }
        let plan = DownloadStoragePlanner.plan(items: items, limitBytes: context.limitBytes)
        for guid in plan.delete { deleteDownload(guid: guid) }
        if !plan.delete.isEmpty {
            logger.info("Storage limit: deleting \(plan.delete.count) played download(s)")
        }
        updateAutoDownloadsPausedForStorage(plan.autoDownloadsPaused)
    }

    private func updateAutoDownloadsPausedForStorage(_ paused: Bool) {
        guard autoDownloadsPausedForStorage != paused else { return }
        autoDownloadsPausedForStorage = paused
        logger.info("Storage limit: automatic downloads \(paused ? "paused" : "resumed", privacy: .public)")
    }

    // MARK: - Bulk Operations
    
    /// Delete all downloaded episodes.
    func deleteAllDownloads() {
        for guid in downloadedFiles.keys.sorted() { deleteDownload(guid: guid) }
    }

    /// Delete all downloads whose GUID matches any of the provided set.
    func deleteDownloads(guids: Set<String>) {
        for guid in guids.sorted() { deleteDownload(guid: guid) }
    }

    /// How many times `fileSize(for:)` read a size from disk. For tests.
    @ObservationIgnored private(set) var fileSizeReadCount = 0

    /// Each download's size as read from its file, and the file it was read from. The limit is planned on every
    /// finalization and foreground, and read every download's size from disk each time. Dropped when the
    /// download is replaced or deleted.
    @ObservationIgnored private var fileSizes: [String: (url: URL, bytes: Int64)] = [:]

    /// File size in bytes for a downloaded episode, or 0 if not downloaded.
    func fileSize(for guid: String) -> Int64 {
        guard let url = downloadedFiles[guid] else { return 0 }
        if let cached = fileSizes[guid], cached.url == url { return cached.bytes }
        fileSizeReadCount += 1
        guard let attrs = try? fileManager.attributesOfItem(atPath: url.path),
              let size = attrs[.size] as? Int64 else { return 0 }
        fileSizes[guid] = (url, size)
        return size
    }
    
    /// When an episode's audio file landed on disk, or nil if not downloaded.
    ///
    /// Read from the file's own modification date rather than tracked
    /// separately: the file IS the download, so its timestamp cannot drift out
    /// of sync with the thing it describes, and there is no extra state to
    /// migrate or to lose when a manifest repair rebuilds `downloadedFiles`.
    ///
    /// Mirrors `fileSize(for:)` in cost — one `attributesOfItem` per call — so
    /// callers should resolve it once per list build, not once per row redraw.
    func downloadDate(for guid: String) -> Date? {
        guard let url = downloadedFiles[guid],
              let attrs = try? fileManager.attributesOfItem(atPath: url.path) else { return nil }
        return attrs[.modificationDate] as? Date
    }

    /// Total size of all downloads in bytes.
    var totalDownloadSize: Int64 {
        downloadedFiles.keys.reduce(0) { $0 + fileSize(for: $1) }
    }
}

// MARK: - URLSessionDownloadDelegate

extension DownloadManager: URLSessionDownloadDelegate {
    /// The task's source context: a JSON envelope in `taskDescription`, or a bare GUID from an older build.
    private func sourceContext(of task: URLSessionTask, in session: URLSession) -> DownloadTaskSourceContext? {
        guard let description = task.taskDescription else { return nil }
        let identifier = Self.transferIdentifier(of: task, in: session)
        if let known = decodedTaskContexts[identifier], known.description == description { return known.context }
        guard let context = decodeTaskDescription(description) else { return nil }
        decodedTaskContexts[identifier] = (description, context)
        return context
    }

    /// `task`'s `DownloadTaskID` in `session`.
    private static func transferIdentifier(of task: URLSessionTask, in session: URLSession) -> Int {
        DownloadTaskID.make(taskIdentifier: task.taskIdentifier,
                            session: sessionKind(forIdentifier: session.configuration.identifier))
    }

    private func acceptsCallback(taskIdentifier: Int, guid: String, transferID: UUID? = nil) -> Bool {
        // Waiting protected requests have no live token; retirement still fences callbacks from older work.
        guard !isLocallyRetired(guid: guid, transferID: transferID) else { return false }
        if let transferID, let current = transferTokens[guid], transferID != current { return false }
        guard !retiredBackgroundTasks.contains(taskIdentifier) else { return false }
        guard let current = transferTokens[guid] else {
            // A cold delivery can arrive before task enumeration or before the accepted receipt has
            // been restored. Check the bounded durable owner before a callback can mutate runtime state.
            if let receipt = acceptedRequestReceipts[guid], receipt.payload.context.transferID != transferID {
                return false
            }
            let context = DownloadTaskSourceContext(guid: guid, podcastURL: nil, originalAudioURL: nil,
                transferID: transferID)
            return (try? sourceMetadataStore.completedRecovery.acceptsRestoredTransfer(context)) == true
        }
        return backgroundTokens[taskIdentifier] == current
    }

    nonisolated func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didFinishDownloadingTo location: URL) {
        MainActor.assumeIsolated {
            guard let context = sourceContext(of: downloadTask, in: session),
                  let requestURL = downloadTask.originalRequest?.url ?? downloadTask.currentRequest?.url
                    ?? context.originalAudioURL.flatMap({ URL(string: $0) }) else {
                logger.error("A finished download task has no request URL — dropping it")
                return
            }
            handleTaskFinished(taskIdentifier: Self.transferIdentifier(of: downloadTask, in: session),
                               context: context, location: location,
                               responseStatus: (downloadTask.response as? HTTPURLResponse)?.statusCode,
                               requestURL: requestURL, mimeType: downloadTask.response?.mimeType)
        }
    }

    nonisolated func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didWriteData bytesWritten: Int64, totalBytesWritten: Int64, totalBytesExpectedToWrite: Int64) {
        MainActor.assumeIsolated {
            guard let context = sourceContext(of: downloadTask, in: session) else { return }
            handleTaskProgress(taskIdentifier: Self.transferIdentifier(of: downloadTask, in: session),
                               context: context, written: totalBytesWritten, expected: totalBytesExpectedToWrite)
        }
    }

    nonisolated func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        MainActor.assumeIsolated {
            defer { decodedTaskContexts.removeValue(forKey: Self.transferIdentifier(of: task, in: session)) }
            guard error != nil, let context = sourceContext(of: task, in: session) else { return }
            handleTaskCompleted(taskIdentifier: Self.transferIdentifier(of: task, in: session),
                                context: context, requestURL: task.originalRequest?.url ?? task.currentRequest?.url,
                                error: error)
        }
    }

    nonisolated func urlSessionDidFinishEvents(forBackgroundURLSession session: URLSession) {
        MainActor.assumeIsolated {
            completeBackgroundEvents(forSessionIdentifier: session.configuration.identifier)
        }
    }
}

// MARK: - Unstarted transport

/// `DownloadManager.transport` before `init` assigns the real one: the sessions take the manager as their delegate,
/// so they can only be made after `super.init()`. Nothing calls it; every method asserts and does nothing.
private final class UnstartedDownloadTransport: DownloadTransport {
    func start(context: DownloadTaskSourceContext, url: URL, session: DownloadSessionKind) throws -> Int {
        assertionFailure("transport used before init assigned it")
        throw CancellationError()
    }

    func resume(context: DownloadTaskSourceContext, resumeData: Data, session: DownloadSessionKind) throws -> Int {
        assertionFailure("transport used before init assigned it")
        throw CancellationError()
    }

    func cancelProducingResumeData(taskIdentifier: Int) async -> Data? {
        assertionFailure("transport used before init assigned it")
        return nil
    }

    func cancel(taskIdentifier: Int) {
        assertionFailure("transport used before init assigned it")
    }

    func allTasks() async -> [DownloadTransportTask] {
        assertionFailure("transport used before init assigned it")
        return []
    }
}

// MARK: - Download Task

struct DownloadTask: Identifiable {
    let id = UUID()
    let guid: String
    let url: String
    var progress: Double
    var status: DownloadStatus
    /// Bytes received and the total expected so far (0 until the server says), for "12 of 48 MB".
    var bytesWritten: Int64 = 0
    var bytesExpected: Int64 = 0
    /// The session this download runs on.
    var session: DownloadSessionKind = .anyNetwork
    /// A protected (Basic auth) feed: it downloads in the foreground and cannot pause.
    var isProtected: Bool = false
    var failure: DownloadFailureReason? = nil

    /// Applies one progress tick as a single write, so observers are told once per tick.
    mutating func recordProgress(written: Int64, expected: Int64) {
        bytesWritten = written
        guard expected > 0 else { return }
        bytesExpected = expected
        progress = Double(written) / Double(expected)
    }
}

enum DownloadStatus {
    case downloading, completed, failed, paused, waitingForWiFi
}

// MARK: - Background event latch

/// Whether the events of one background session have been delivered for the system completion handler that is, or is
/// about to be, waiting on them.
///
/// The system hands the app a handler (`handleEventsForBackgroundURLSession`) for each batch of events and expects
/// it back once the batch has been delivered (`urlSessionDidFinishEvents`) and processed. Usually the handler comes
/// first. At a background launch the sessions are recreated before the app delegate is called, so the first batch
/// can be delivered first, and the handler that follows belongs to it. A flag that only ever turned on released
/// every later wake's handler at once, before that wake's events had arrived. The handler is released once and the
/// latch starts over, and a batch delivered with no handler waiting can be claimed only if it was the process's
/// first and the handler follows closely: that is a launch, not a long-lived process.
struct BackgroundEventLatch: Equatable {
    enum State: Equatable {
        /// No batch is waiting on a handler.
        case idle
        /// A handler is held; its events are not delivered yet.
        case waiting
        /// The process's first batch was delivered before any handler arrived.
        case deliveredEarly(at: Date)
        /// The handler's batch has been delivered; it can be released once finalizations settle.
        case delivered
    }

    private(set) var state: State = .idle
    private(set) var batchesDelivered = 0

    /// How long a first batch delivered before any handler can still be claimed by the handler that follows. A launch
    /// takes seconds; the next background wake of a long-lived process takes longer to come.
    static let earlyDeliveryWindow: TimeInterval = 60

    var isDelivered: Bool { state == .delivered }

    /// A handler arrived: it is for the next batch, unless that batch was delivered a moment ago.
    mutating func handlerArrived(at now: Date) {
        switch state {
        case .delivered:
            break   // chained onto a handler whose batch is already delivered
        case .deliveredEarly(let at) where now.timeIntervalSince(at) <= Self.earlyDeliveryWindow:
            state = .delivered
        case .idle, .waiting, .deliveredEarly:
            state = .waiting
        }
    }

    /// `urlSessionDidFinishEvents` ran. `handlerWaiting` is whether a handler is held for the session.
    mutating func eventsDelivered(at now: Date, handlerWaiting: Bool) {
        batchesDelivered += 1
        if handlerWaiting { state = .delivered }
        else if batchesDelivered == 1 { state = .deliveredEarly(at: now) }
        else { state = .idle }
    }

    /// The handler was called: its batch is done.
    mutating func handlerReleased() { state = .idle }
}
