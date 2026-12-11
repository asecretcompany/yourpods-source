import Foundation
import WatchConnectivity
import Combine
import WatchKit
import os

// WatchChapter and WatchEpisode live in Services/WatchQueueMerger.swift —
// that file is compiled into both this (watch) target and the main iOS
// target (YourPodsTests needs them to test WatchQueueMerger), so the types
// were moved there rather than duplicated. See WatchQueueMerger.swift.

struct WatchPodcast: Identifiable, Codable, Equatable {
    let id: String // feedUrl
    let title: String
    let feedUrl: String
    let artUri: String?
    let author: String
    /// The show's P3 setting, from the iPhone's library rows. Optional so a library saved by an older build still
    /// decodes; nil reads as off.
    let privacyMode: Bool?
    // Optional for cached libraries written before folders were added.
    let folderId: String?
    let folderName: String?
    let folderOrder: Int?
}

/// Where a phone-free feed check stands for one podcast. No entry: no check since the screen opened.
enum WatchFeedCheckState: Equatable {
    case checking
    /// The episodes are in `libraryEpisodes`, read from the feed rather than sent by the iPhone.
    case found
    case noneFound
    /// The feed URL can't be read from the Watch (a scheme other than http or https, a login embedded in the URL,
    /// or an empty host), or the host wants a login the Watch doesn't have.
    case needsPhone
    case failed
}

// MARK: - Download Manager for on-device downloads
// Concurrency-safety: published state is mutated only on the main queue: the download session
// is created with delegateQueue .main, and every URLSessionDownloadDelegate callback re-hops
// with DispatchQueue.main.async before touching state. No isolation is changed yet; @MainActor is later work.
class WatchDownloadManager: NSObject, ObservableObject, URLSessionDownloadDelegate, @unchecked Sendable {
    static let shared = WatchDownloadManager()
    static let backgroundSessionId = "com.asecretcompany.yourpods.watch.download"

    /// System-provided completion handler for background session events. Set from the
    /// `.backgroundTask(.urlSession)` action (off main), taken on main — see TakeOnceHandler.
    static let backgroundSessionCompletionHandler = TakeOnceHandler()

    /// Who asked for a download. Queue auto-downloads follow queue membership
    /// (the orphan GC may delete their files once the episode leaves the queue);
    /// user-initiated downloads are protected by a persistent manifest and only
    /// removed on explicit delete.
    enum DownloadOrigin: String {
        case queue
        case user
    }

    @Published var activeDownloads: [String: Double] = [:] // episodeId -> progress (0.0-1.0)
    @Published var completedDownloads: Set<String> = []
    /// Episodes whose download failed this session (move failure, declined response, transport error, invalid URL),
    /// and what the failure tells the listener (`WatchAuthPolicy.failure`). Queue pushes don't retry them; an
    /// explicit tap does. Session memory, mutated on main only.
    @Published private(set) var failures: [String: WatchAuthPolicy.DownloadFailure] = [:]

    /// The episodes in `failures`.
    var failedDownloads: Set<String> { Set(failures.keys) }

    /// Episodes the iPhone is sending its own file of, with what the Watch needs to download
    /// each itself if the file never comes. Persisted on every change, so a relaunch still knows what it waits for and
    /// the orphan GC keeps the file when it lands. Main only.
    @Published private(set) var phoneTransfers: [String: WatchPhoneTransfer.Pending] = WatchPhoneTransfer.pending(
        fromDefaultsData: UserDefaults.standard.data(forKey: WatchPhoneTransfer.pendingDefaultsKey)) {
        didSet {
            UserDefaults.standard.set(WatchPhoneTransfer.pendingData(phoneTransfers),
                                      forKey: WatchPhoneTransfer.pendingDefaultsKey)
        }
    }

    /// The iPhone said it is sending the episode's file: wait for it instead of downloading. Main only.
    func beginPhoneTransfer(episodeId: String, pending: WatchPhoneTransfer.Pending) {
        phoneTransfers[episodeId] = pending
        logger.info("⟦phone-file⟧ waiting for the iPhone's file of \(episodeId) (\(self.phoneTransfers.count) pending)")
    }

    /// Stop waiting for the iPhone's file of the episode. Main only.
    func endPhoneTransfer(episodeId: String) {
        guard phoneTransfers[episodeId] != nil else {
            logger.debug("⟦phone-file⟧ \(episodeId): no transfer pending to end")
            return
        }
        phoneTransfers.removeValue(forKey: episodeId)
        logger.info("⟦phone-file⟧ stopped waiting for the iPhone's file of \(episodeId) (\(self.phoneTransfers.count) pending)")
    }

    func isAwaitingPhone(episodeId: String) -> Bool {
        phoneTransfers[episodeId] != nil
    }

    /// The episodes whose Watch download is waiting its turn behind the one running. Published for the
    /// rows; written only by `downloadQueue`'s `didSet`. Main only.
    @Published private(set) var queuedDownloads: Set<String> = []

    func isQueued(episodeId: String) -> Bool {
        queuedDownloads.contains(episodeId)
    }

    /// The iPhone's file of the episode is in Documents under `filename`: record it like a finished download. It came
    /// first, so a Watch download of the same episode still running or queued is cancelled. Main only.
    func completePhoneTransfer(episodeId: String, filename: String, origin: DownloadOrigin) {
        if downloadTasks[episodeId] != nil || downloadQueue.contains(where: { $0.episodeId == episodeId }) {
            logger.info("⟦phone-file⟧ the iPhone's file of \(episodeId) came first: cancelling the Watch's download")
            cancelDownload(episodeId: episodeId)
        }
        recordCompletedDownload(episodeId: episodeId, filename: filename, origin: origin)
        completedDownloads.insert(episodeId)
        // The file supersedes a failure the Watch's own attempt left: the row reads downloaded.
        clearFailure(for: episodeId)
        endPhoneTransfer(episodeId: episodeId)
        onDownloadComplete?(episodeId, filename)
        logger.info("⟦phone-file⟧ received \(episodeId) from the iPhone (origin: \(origin.rawValue, privacy: .public))")
    }

    /// Forget a failure so an explicit request retries the episode.
    func clearFailure(for episodeId: String) {
        failures.removeValue(forKey: episodeId)
    }

    /// A new set of feed logins was applied: forget the "needs your iPhone" failures, so the next queue push retries
    /// them with the Watch's own login. Other failures stay until a tap. Main only.
    func forgetNeedsPhoneFailures() {
        let kept = WatchDownloadHygiene.failuresAfterLoginsArrive(failures)
        let cleared = failures.count - kept.count
        logger.info("⟦watch-logins⟧ new logins applied: cleared \(cleared) needs-iPhone download failures")
        guard cleared > 0 else { return }
        failures = kept
    }

    private var downloadTasks: [String: URLSessionDownloadTask] = [:]
    private var episodeInfo: [String: (url: String, title: String)] = [:]
    /// Downloads waiting for the one running to finish (`maxConcurrentDownloads`). Every change publishes the ids in
    /// `queuedDownloads`, so a row can show the wait. Main only.
    private var downloadQueue: [(episodeId: String, url: String, title: String, feedUrl: String?, origin: DownloadOrigin)] = [] {
        didSet {
            let ids = Set(downloadQueue.map(\.episodeId))
            if ids != queuedDownloads { queuedDownloads = ids }
        }
    }
    private var stallTimers: [String: Timer] = [:]
    private var lastBytesReceived: [String: Date] = [:]
    
    private let logger = Logger(subsystem: "com.yourpods", category: "WatchDownload")
    
    /// Observers for background/foreground lifecycle notifications.
    private var backgroundObserver: Any?
    private var foregroundObserver: Any?
    
    /// Whether to restrict downloads to Wi-Fi only (blocks watch cellular radio).
    private var currentWifiOnly: Bool = true
    
    private lazy var session: URLSession = {
        let config = URLSessionConfiguration.background(withIdentifier: Self.backgroundSessionId)
        config.isDiscretionary = false          // download ASAP, not at system discretion
        config.sessionSendsLaunchEvents = true  // wake app on download completion
        config.allowsCellularAccess = true      // per-task override in startDownload()
        config.timeoutIntervalForResource = 3600   // don't let a dead download hold the radio path all day
        // The config's headers ride along on every task. A feed login never
        // does: a background session follows redirects without calling the
        // delegate, so a header set up front couldn't be held to
        // RedirectAuthPolicy on a redirect. The login goes only through the
        // challenge handler, which sees each hop's host and protocol. A watch
        // download and a phone download are two separate requests to the host.
        config.httpAdditionalHeaders = ["User-Agent": HTTPUserAgent.thirdParty]
        return URLSession(configuration: config, delegate: self, delegateQueue: .main)
    }()

    override init() {
        super.init()
        // Enable once — the computed property below is a pure read.
        WKInterfaceDevice.current().isBatteryMonitoringEnabled = true
        setupLifecycleObservers()
    }
    
    /// CAROUSEL FIX: Observe background/foreground transitions to manage stall timers.
    ///
    /// Problem: When the app is suspended, time passes but no download bytes arrive.
    /// On resume, `lastBytesReceived` timestamps are stale, so every active download
    /// appears "stalled" and gets falsely cancelled.
    ///
    /// Fix: Invalidate timers on background entry, reset timestamps on foreground resume.
    private func setupLifecycleObservers() {
        backgroundObserver = NotificationCenter.default.addObserver(
            forName: WKApplication.willResignActiveNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            self?.logger.debug("Background entry — invalidating stall timers")
            self?.invalidateAllStallTimers()
        }
        
        foregroundObserver = NotificationCenter.default.addObserver(
            forName: WKApplication.didBecomeActiveNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            guard let self else { return }
            // Reset timestamps so active downloads don't appear stalled
            let now = Date()
            for key in self.lastBytesReceived.keys {
                self.lastBytesReceived[key] = now
            }
            // Restart stall timers for any active downloads
            for episodeId in self.downloadTasks.keys {
                self.startStallTimer(for: episodeId)
            }
            if !self.downloadTasks.isEmpty {
                self.logger.debug("Foreground resume — reset stall timers for \(self.downloadTasks.count) downloads")
            }
        }
    }
    
    var onDownloadComplete: ((String, String) -> Void)? // (episodeId, localPath)
    
    /// Force the background URLSession to connect so the system can deliver
    /// pending download completion events. Must be called during background
    /// launch for `.backgroundTask(.urlSession(...))` to work.
    ///
    /// Without this, the lazy `session` property is never initialized during
    /// background wakes, so `urlSessionDidFinishEvents` is never called and
    /// the CAROUSEL watchdog kills the app after 45 seconds.
    /// See: Crash 55435E1D — watchOS background URLSession watchdog transgression.
    func reconnectBackgroundSession() {
        // CAROUSEL FIX: Invalidate all stall timers from a previous foreground
        // session. Stale repeating timers accumulate across suspend/wake cycles,
        // adding main-thread work every 60s until the watchdog kills the app.
        invalidateAllStallTimers()
        _ = session  // Force lazy initialization — connects to the system's background session
        logger.debug("Background session reconnected for pending event delivery")
    }
    
    /// Invalidate all active stall detection timers.
    /// Called on background reconnect to prevent stale timers from accumulating.
    func invalidateAllStallTimers() {
        for (_, timer) in stallTimers {
            timer.invalidate()
        }
        stallTimers.removeAll()
    }
    
    /// Check if battery is too low for downloads (< 10%, and not charging)
    private var isBatteryTooLow: Bool {
        let device = WKInterfaceDevice.current()
        return WatchDownloadHygiene.batteryTooLowForDownload(level: device.batteryLevel,
            charging: device.batteryState == .charging || device.batteryState == .full)
    }

    /// Whether a Watch download could start now, as far as the battery goes. A fallback from the iPhone's file reads
    /// it first, so a low battery never ends a wait the iPhone may still answer.
    var batteryAllowsDownload: Bool {
        !isBatteryTooLow
    }
    
    /// Max concurrent downloads to avoid radio contention
    private let maxConcurrentDownloads = 1
    
    /// Update the Wi-Fi-only network policy. New downloads will respect this;
    /// in-flight downloads are not interrupted.
    func updateNetworkPolicy(wifiOnly: Bool) {
        currentWifiOnly = wifiOnly
    }
    
    /// - Parameter feedUrl: the episode's feed, whose login answers the host's challenge. Nil when unknown (an
    ///   older iPhone build); the download then goes without a login.
    func startDownload(episodeId: String, url: String, title: String, feedUrl: String?, origin: DownloadOrigin) {
        guard downloadTasks[episodeId] == nil else {
            logger.debug("Download already in progress for \(episodeId)")
            return
        }

        guard !downloadQueue.contains(where: { $0.episodeId == episodeId }) else {
            logger.debug("Download already queued for \(episodeId)")
            return
        }

        // Skip if battery too low. The listener's own tap must not end in silence: it reads "Couldn't download", which a
        // tap retries. A queue auto-download stays silent; the next queue push tries again.
        if isBatteryTooLow {
            if let failure = WatchDownloadHygiene.batterySkipFailure(userOrigin: origin == .user) {
                failures[episodeId] = failure
            }
            logger.info("Skipping download for \(episodeId) — battery too low (origin: \(origin.rawValue, privacy: .public))")
            return
        }

        // Queue if max concurrent reached
        if downloadTasks.count >= maxConcurrentDownloads {
            logger.debug("Queueing download for \(title) (max concurrent reached)")
            downloadQueue.append((episodeId: episodeId, url: url, title: title, feedUrl: feedUrl, origin: origin))
            return
        }

        guard let downloadUrl = URL(string: url) else {
            logger.error("Invalid URL for download: \(url)")
            failures[episodeId] = .failed
            return
        }

        logger.info("Starting on-watch download for: \(title) (wifiOnly: \(self.currentWifiOnly), origin: \(origin.rawValue))")
        episodeInfo[episodeId] = (url, title)
        activeDownloads[episodeId] = 0.0
        lastBytesReceived[episodeId] = Date()

        // Persist a registry entry so a background-relaunch completion can
        // still resolve the deterministic filename for this episode.
        var registry = (UserDefaults.standard.dictionary(forKey: "watch_download_registry") as? [String: String]) ?? [:]
        registry[episodeId] = WatchDownloadHygiene.filename(forEpisodeId: episodeId)
        UserDefaults.standard.set(registry, forKey: "watch_download_registry")

        // Persist the origin alongside the registry entry so a completion that
        // arrives via a background relaunch (in-memory state gone) can still
        // tell whether this was a user-initiated download that needs manifest
        // protection from the orphan GC.
        var origins = (UserDefaults.standard.dictionary(forKey: "watch_download_origins") as? [String: String]) ?? [:]
        origins[episodeId] = origin.rawValue
        UserDefaults.standard.set(origins, forKey: "watch_download_origins")

        // And the feed, so the challenge handler can find its login after a background relaunch. A URL, not a
        // secret. Assigning nil drops a mapping left from an earlier download of the same episode.
        var feeds = (UserDefaults.standard.dictionary(forKey: Self.downloadFeedsKey) as? [String: String]) ?? [:]
        feeds[episodeId] = feedUrl
        UserDefaults.standard.set(feeds, forKey: Self.downloadFeedsKey)

        var request = URLRequest(url: downloadUrl)
        request.allowsCellularAccess = !currentWifiOnly
        request.applyYourPodsUserAgent()
        
        let task = session.downloadTask(with: request)
        task.taskDescription = episodeId
        downloadTasks[episodeId] = task
        task.resume()
        
        // Start stall detection timer (5 minutes)
        startStallTimer(for: episodeId)
    }
    
    private func startStallTimer(for episodeId: String) {
        stallTimers[episodeId]?.invalidate()
        stallTimers[episodeId] = Timer.scheduledTimer(withTimeInterval: 60, repeats: true) { [weak self] _ in
            guard let self = self else { return }
            if let lastReceived = self.lastBytesReceived[episodeId],
               Date().timeIntervalSince(lastReceived) > 300 { // 5 minutes no progress
                self.logger.warning("Download stalled for \(episodeId) — cancelling")
                self.cancelDownload(episodeId: episodeId)
                // A stall isn't the listener's cancel: the row reads "Couldn't download", which a tap retries.
                self.failures[episodeId] = .failed
            }
        }
    }
    
    func cancelDownload(episodeId: String) {
        // One waiting its turn too, or it would start later anyway.
        downloadQueue.removeAll { $0.episodeId == episodeId }
        downloadTasks[episodeId]?.cancel()
        downloadTasks.removeValue(forKey: episodeId)
        activeDownloads.removeValue(forKey: episodeId)
        episodeInfo.removeValue(forKey: episodeId)
        stallTimers[episodeId]?.invalidate()
        stallTimers.removeValue(forKey: episodeId)
        lastBytesReceived.removeValue(forKey: episodeId)
        removeDownloadRegistryEntry(for: episodeId)

        // Start next queued download if any
        processQueue()
    }

    /// Remove this episode's persisted registry + origin entries. Called on
    /// completion, failure, and cancellation so the registry only ever reflects
    /// in-flight downloads (never a stale reference the orphan GC would then
    /// treat as "still referenced").
    private func removeDownloadRegistryEntry(for episodeId: String) {
        var registry = (UserDefaults.standard.dictionary(forKey: "watch_download_registry") as? [String: String]) ?? [:]
        registry.removeValue(forKey: episodeId)
        UserDefaults.standard.set(registry, forKey: "watch_download_registry")

        var origins = (UserDefaults.standard.dictionary(forKey: "watch_download_origins") as? [String: String]) ?? [:]
        origins.removeValue(forKey: episodeId)
        UserDefaults.standard.set(origins, forKey: "watch_download_origins")

        var feeds = (UserDefaults.standard.dictionary(forKey: Self.downloadFeedsKey) as? [String: String]) ?? [:]
        feeds.removeValue(forKey: episodeId)
        UserDefaults.standard.set(feeds, forKey: Self.downloadFeedsKey)
    }

    /// Persisted origin for an in-flight download (survives background relaunch).
    private func downloadOrigin(for episodeId: String) -> DownloadOrigin? {
        let origins = (UserDefaults.standard.dictionary(forKey: "watch_download_origins") as? [String: String]) ?? [:]
        return origins[episodeId].flatMap(DownloadOrigin.init(rawValue:))
    }

    /// `[episodeId: feedUrl]` for in-flight downloads, beside `watch_download_registry`.
    private static let downloadFeedsKey = "watch_download_feeds"

    /// The feed an in-flight download belongs to, or nil when none was known (an older iPhone build). Any thread:
    /// it reads only `UserDefaults`, so it works after a background relaunch before any main-queue state is back.
    private static func persistedFeedUrl(forDownload episodeId: String) -> String? {
        let feeds = (UserDefaults.standard.dictionary(forKey: downloadFeedsKey) as? [String: String]) ?? [:]
        return feeds[episodeId]
    }

    /// What a failed download tells the listener. Read before the registry entry (and with it the feed) is
    /// removed, or a refused login would read as "no login on the Watch". No known feed counts as no login: a
    /// 401 or 403 then reads "Needs your iPhone". Any thread; the store is lock-guarded.
    private static func classifyFailure(episodeId: String, httpStatus: Int?,
                                        errorCode: URLError.Code?) -> WatchAuthPolicy.DownloadFailure {
        let login = persistedFeedUrl(forDownload: episodeId).flatMap(WatchFeedCredentialStore.shared.credential(forFeedUrl:))
        return WatchAuthPolicy.failure(httpStatus: httpStatus, errorCode: errorCode, hadCredential: login != nil)
    }

    // MARK: - Completed-download manifest (user-origin GC protection)
    //
    // libraryEpisodes is never persisted, and recent/queue lists can be empty
    // in a freshly relaunched process. A user-initiated download referenced
    // only by such a list would look "orphaned" to the GC after any relaunch.
    // The manifest is the persistent record that a user explicitly downloaded
    // a file — those files are only ever removed by an explicit delete.
    // Queue auto-downloads are intentionally NOT in the manifest: their files
    // follow queue membership (that is the GC's cleanup purpose), and the
    // queue list itself is persisted (saved_episodes).
    //
    // All manifest reads/writes are main-thread confined: completion callbacks
    // arrive on the session's main delegate queue, deleteLocalFile runs on
    // main, and the GC reads inside its main.sync snapshot / removes via a
    // main.async hop — so there is no cross-queue read-modify-write.

    private static let completedManifestKey = "watch_completed_downloads"

    /// Record a completed user-origin download. No-op for queue-origin.
    private func recordCompletedDownload(episodeId: String, filename: String, origin: DownloadOrigin) {
        guard origin == .user else { return }
        var manifest = (UserDefaults.standard.dictionary(forKey: Self.completedManifestKey) as? [String: String]) ?? [:]
        manifest[episodeId] = filename
        UserDefaults.standard.set(manifest, forKey: Self.completedManifestKey)
    }

    /// Explicit user delete — the episode's file no longer needs GC protection.
    func removeCompletedDownloadRecord(for episodeId: String) {
        var manifest = (UserDefaults.standard.dictionary(forKey: Self.completedManifestKey) as? [String: String]) ?? [:]
        manifest.removeValue(forKey: episodeId)
        UserDefaults.standard.set(manifest, forKey: Self.completedManifestKey)
    }

    /// The completed user-origin download paths, keyed by exact episode ID. Main thread only.
    func completedUserDownloads() -> [String: String] {
        UserDefaults.standard.dictionary(forKey: Self.completedManifestKey) as? [String: String] ?? [:]
    }

    /// Filenames of completed user-origin downloads — the orphan GC must
    /// never delete these. Main thread only.
    func completedUserDownloadFilenames() -> Set<String> {
        Set(completedUserDownloads().values)
    }

    /// Drop manifest entries whose file the GC just deleted, so the manifest
    /// can't accumulate references to files that no longer exist. Main thread
    /// only. (In normal operation the GC never deletes a manifest-protected
    /// file — this is defensive consistency, not a hot path.)
    func removeManifestEntries(pointingTo deletedFilenames: Set<String>) {
        var manifest = (UserDefaults.standard.dictionary(forKey: Self.completedManifestKey) as? [String: String]) ?? [:]
        let stale = manifest.filter { deletedFilenames.contains($0.value) }
        guard !stale.isEmpty else { return }
        for (episodeId, filename) in stale {
            manifest.removeValue(forKey: episodeId)
            logger.info("Removed manifest entry for deleted file: \(episodeId) → \(filename)")
        }
        UserDefaults.standard.set(manifest, forKey: Self.completedManifestKey)
    }

    private func processQueue() {
        guard downloadTasks.count < maxConcurrentDownloads,
              !downloadQueue.isEmpty else { return }
        let next = downloadQueue.removeFirst()
        startDownload(episodeId: next.episodeId, url: next.url, title: next.title, feedUrl: next.feedUrl, origin: next.origin)
    }
    
    // MARK: - URLSessionDownloadDelegate
    
    nonisolated func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didFinishDownloadingTo location: URL) {
        guard let episodeId = downloadTask.taskDescription else { return }
        
        let fileManager = FileManager.default
        let documentsURL = fileManager.urls(for: .documentDirectory, in: .userDomainMask)[0]

        // Deterministic filename — hashValue is process-seeded, so deriving
        // the name from it meant a relaunch could re-download the same
        // episode under a second filename.
        let filename = WatchDownloadHygiene.filename(forEpisodeId: episodeId)

        let destinationURL = documentsURL.appendingPathComponent(filename)

        // An error page is not the episode. Kept, it would be recorded and played instead
        // of streaming, for good. Leave the temp file for the system to delete, and finish
        // like a failed download: nothing recorded, the queue moves on.
        guard WatchDownloadHygiene.acceptsDownloadResponse(downloadTask.response) else {
            let status = (downloadTask.response as? HTTPURLResponse)?.statusCode
            logger.error("Declining download for \(episodeId): HTTP \(status ?? 0) — the response body is not an episode")
            let failure = Self.classifyFailure(episodeId: episodeId, httpStatus: status, errorCode: nil)
            DispatchQueue.main.async {
                self.downloadTasks.removeValue(forKey: episodeId)
                self.activeDownloads.removeValue(forKey: episodeId)
                self.failures[episodeId] = failure
                self.stallTimers[episodeId]?.invalidate()
                self.stallTimers.removeValue(forKey: episodeId)
                self.lastBytesReceived.removeValue(forKey: episodeId)
                self.episodeInfo.removeValue(forKey: episodeId)
                self.removeDownloadRegistryEntry(for: episodeId)
                self.processQueue()
            }
            return
        }

        // CRITICAL: For background URLSessions, the temp file at `location` is
        // deleted when this callback returns. The file MUST be moved synchronously.
        do {
            if fileManager.fileExists(atPath: destinationURL.path) {
                try fileManager.removeItem(at: destinationURL)
            }
            try fileManager.moveItem(at: location, to: destinationURL)
            logger.info("Download complete for \(episodeId): \(destinationURL.path)")
            
            DispatchQueue.main.async {
                self.downloadTasks.removeValue(forKey: episodeId)
                self.activeDownloads.removeValue(forKey: episodeId)
                self.completedDownloads.insert(episodeId)
                self.stallTimers[episodeId]?.invalidate()
                self.stallTimers.removeValue(forKey: episodeId)
                self.lastBytesReceived.removeValue(forKey: episodeId)
                self.episodeInfo.removeValue(forKey: episodeId)
                // Read the persisted origin BEFORE registry cleanup removes it.
                if let origin = self.downloadOrigin(for: episodeId) {
                    self.recordCompletedDownload(episodeId: episodeId, filename: filename, origin: origin)
                } else {
                    self.logger.warning("No persisted origin for completed download \(episodeId) — treating as user download so it can't be GC'd")
                    self.recordCompletedDownload(episodeId: episodeId, filename: filename, origin: .user)
                }
                self.removeDownloadRegistryEntry(for: episodeId)
                // First completion wins: a file the iPhone still sends finds this one and is discarded.
                self.endPhoneTransfer(episodeId: episodeId)
                self.onDownloadComplete?(episodeId, filename)
                self.processQueue()
            }
        } catch {
            logger.error("Failed to move downloaded file: \(error.localizedDescription)")
            DispatchQueue.main.async {
                self.downloadTasks.removeValue(forKey: episodeId)
                self.activeDownloads.removeValue(forKey: episodeId)
                self.failures[episodeId] = .failed
                self.episodeInfo.removeValue(forKey: episodeId)
                self.removeDownloadRegistryEntry(for: episodeId)
                self.processQueue()
            }
        }
    }
    
    nonisolated func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didWriteData bytesWritten: Int64, totalBytesWritten: Int64, totalBytesExpectedToWrite: Int64) {
        guard let episodeId = downloadTask.taskDescription else { return }
        
        let progress = totalBytesExpectedToWrite > 0
            ? Double(totalBytesWritten) / Double(totalBytesExpectedToWrite)
            : 0.0
        
        DispatchQueue.main.async {
            // Every chunk restarts the stall clock. Only a new rounded percent is published: the player and the queue
            // observe it while audio plays (a hot path).
            self.lastBytesReceived[episodeId] = Date()
            guard WatchDownloadHygiene.publishesProgress(previous: self.activeDownloads[episodeId], new: progress) else { return }
            self.activeDownloads[episodeId] = progress
        }
    }
    
    nonisolated func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        guard let episodeId = task.taskDescription, error != nil else { return }
        
        logger.error("Download failed for \(episodeId): \(error?.localizedDescription ?? "unknown")")
        // A cancel is the listener's (or the hygiene pass's) choice, not a failure to remember. A refused login is
        // never answered with a cancel, so it doesn't end up here as one (see the challenge handler).
        let errorCode = (error as? URLError)?.code
        let failure = errorCode == .cancelled ? nil : Self.classifyFailure(
            episodeId: episodeId, httpStatus: (task.response as? HTTPURLResponse)?.statusCode, errorCode: errorCode)

        DispatchQueue.main.async {
            self.downloadTasks.removeValue(forKey: episodeId)
            self.activeDownloads.removeValue(forKey: episodeId)
            if let failure { self.failures[episodeId] = failure }
            self.stallTimers[episodeId]?.invalidate()
            self.stallTimers.removeValue(forKey: episodeId)
            self.lastBytesReceived.removeValue(forKey: episodeId)
            self.episodeInfo.removeValue(forKey: episodeId)
            self.removeDownloadRegistryEntry(for: episodeId)
            self.processQueue()
        }
    }

    /// Answers a host's login challenge with the episode's feed login, as `WatchAuthPolicy` (and through it
    /// `RedirectAuthPolicy`) decides: the only way a login reaches a Watch download. It can run after a
    /// background relaunch, before any main-queue state is back, so it reads only the persisted feed and the
    /// lock-guarded credential store.
    nonisolated func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        didReceive challenge: URLAuthenticationChallenge,
        completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void
    ) {
        let space = challenge.protectionSpace
        let episodeId = task.taskDescription ?? "?"
        // Server trust arrives here too, on every https download; only a login challenge needs the feed and the
        // Keychain, and only a login challenge is logged.
        let isLoginChallenge = WatchAuthPolicy.isLoginChallenge(method: space.authenticationMethod)
        let feedUrl = isLoginChallenge ? task.taskDescription.flatMap(Self.persistedFeedUrl(forDownload:)) : nil
        let credential = feedUrl.flatMap(WatchFeedCredentialStore.shared.credential(forFeedUrl:))
        // On a repeat challenge, URLSession names the login that failed. A login it cached for the session (an older
        // password, or another feed's on the same host) failing doesn't mean the current one would.
        let failedLogin = WatchAuthPolicy.failedLogin(proposedUser: challenge.proposedCredential?.user,
                                                      proposedPassword: challenge.proposedCredential?.password,
                                                      current: credential)
        let answer = WatchAuthPolicy.answer(
            method: space.authenticationMethod, host: space.host, challengeProtocol: space.protocol,
            originalURL: task.originalRequest?.url, previousFailureCount: challenge.previousFailureCount,
            failedLogin: failedLogin, hasCredential: credential != nil)
        switch (answer, credential) {
        case (.useCredential, let credential?):
            logger.info("⟦watch-logins⟧ answering a download's login challenge for \(episodeId) (earlier failures: \(challenge.previousFailureCount))")
            completionHandler(.useCredential, URLCredential(user: credential.username, password: credential.password,
                                                            persistence: .forSession))
        case (.rejectLogin, _):
            // The host refused the login. Default handling, not a cancel (spike E): a cancelled
            // challenge ends the task with URLError.cancelled, which didCompleteWithError takes for the listener's
            // cancel. This way the 401 reaches didFinishDownloadingTo, whose acceptsDownloadResponse check declines
            // it and records the failure.
            logger.info("⟦watch-logins⟧ the host refused the login for \(episodeId)")
            completionHandler(.performDefaultHandling, nil)
        default:
            if isLoginChallenge {
                // Declined: say why, read from what this handler knows (the policy alone made the decision). Never
                // the host, the feed or the username.
                let reason = feedUrl == nil ? "noFeedKnown" : credential == nil ? "noLogin" : "refusedByPolicy"
                logger.info("⟦watch-logins⟧ declined a download's login challenge for \(episodeId): \(reason, privacy: .public)")
            }
            completionHandler(.performDefaultHandling, nil)
        }
    }

    /// Called by the system when all background session events have been delivered.
    nonisolated func urlSessionDidFinishEvents(forBackgroundURLSession session: URLSession) {
        DispatchQueue.main.async {
            Self.backgroundSessionCompletionHandler.take()?()
        }
    }
}

// Concurrency-safety: published state is mutated only on the main queue: WCSession callbacks hop
// with DispatchQueue.main.async, and delegate methods read only immutable state before hopping.
// No isolation is changed yet; @MainActor is later work.
class WatchSessionManager: NSObject, ObservableObject, WCSessionDelegate, @unchecked Sendable {
    // MARK: - Singleton
    /// Singleton — survives SwiftUI App struct recreation during background wakes.
    /// Without this, watchOS creates a new WatchSessionManager on background wake
    /// but WCSession.default.delegate still points to the old instance → the new
    /// UI never receives data and appears frozen.
    static let shared = WatchSessionManager()
    @Published var episodes: [WatchEpisode] = []
    @Published var playbackSpeed: Double = 1.0
    @Published var positionSyncInterval: Double = 30.0
    /// User-configured skip intervals, synced from the iPhone's SettingsManager
    /// (skip-interval parity). Defaults mirror the iPhone's defaults.
    @Published var skipForwardSeconds: Int = UserDefaults.standard.object(forKey: "skipForwardSeconds") as? Int ?? 30
    @Published var skipBackwardSeconds: Int = UserDefaults.standard.object(forKey: "skipBackwardSeconds") as? Int ?? 15
    /// How far the iPhone's skips move for the episode it has loaded: that show's own distances, else the iPhone's globals.
    /// Only the remote player reads these, because its skips run on the iPhone; standalone playback uses
    /// the globals above. nil when the iPhone's build does not send them, and then the remote player shows the globals.
    @Published var phoneSkipForwardSeconds: Int?
    @Published var phoneSkipBackwardSeconds: Int?
    /// Tracks WCSession reachability so views can distinguish "still loading"
    /// from "the phone is unreachable" instead of spinning forever.
    @Published var isPhoneReachable: Bool = false
    /// Feed URLs whose most recent episode-list request failed (e.g. transfer
    /// timeout). Lets the episodes view resolve to an error state instead of
    /// spinning forever when the request errors after being sent.
    @Published var episodeRequestFailed: Set<String> = []
    /// Lets the Library screen tell "asking the iPhone" from "the iPhone did not answer".
    @Published var libraryLoadState: WatchLibraryLoadState = .idle
    /// Phone-free feed checks, by feed URL (spec: watch-standalone-refresh).
    @Published var feedCheckState: [String: WatchFeedCheckState] = [:]
    /// The running check per feed URL, so leaving the screen or the phone's answer can cancel it.
    private var feedCheckTasks: [String: Task<Void, Never>] = [:]
    /// The feed each feed-check episode came from, by guid, so its actions can name it.
    /// Memory only, like the results: after a relaunch those actions go out without it.
    private var feedCheckSources: [String: String] = [:]

    // Remote Control State
    @Published var remoteTitle: String = "Not Playing"
    @Published var remoteArtist: String = ""
    @Published var remoteIsPlaying: Bool = false
    @Published var remoteEpisodeId: String? = nil
    
    // Library (subscriptions)
    @Published var library: [WatchPodcast] = []
    @Published var libraryEpisodes: [String: [WatchEpisode]] = [:] // feedUrl -> episodes
    
    // Recently Updated (cross-podcast, newest unplayed episodes)
    @Published var recentEpisodes: [WatchEpisode] = []
    /// Maximum number of recently updated episodes to display on watch.
    static let recentEpisodesLimit = 10
    
    // On-device download manager
    let downloadManager = WatchDownloadManager.shared
    
    private let logger = Logger(subsystem: "com.yourpods", category: "WatchSession")
    
    /// Serial queue for UserDefaults persistence — keeps saves off the main thread.
    /// watchOS has an extremely aggressive 2-second main thread watchdog;
    /// synchronous JSON encode + UserDefaults write can take 200-500ms
    /// with large queues, accumulating into watchdog kills.
    private let persistenceQueue = DispatchQueue(label: "com.yourpods.watch.persistence", qos: .utility)
    
    /// Debounce work items for each persistence key — rapid queue updates
    /// from iPhone are coalesced into a single write.
    private var saveEpisodesWorkItem: DispatchWorkItem?
    private var saveLibraryWorkItem: DispatchWorkItem?
    private var saveRecentWorkItem: DispatchWorkItem?
    
    /// The currently-playing episode (looked up from episodes list)
    var currentEpisode: WatchEpisode? {
        guard let id = remoteEpisodeId else { return nil }
        return episodes.first(where: { $0.id == id })
    }
    
    /// Whether WCSession has already been activated in this process lifetime.
    /// Guards against duplicate activation when SwiftUI recreates the App struct.
    private var sessionActivated = false
    
    /// Whether activate() has been called from onAppear.
    /// Guards against @Published mutations before SwiftUI's observation is ready.
    /// See: Intermittent crash in YourPodsWatch_Watch_AppApp.$main()
    private var hasBeenActivated = false

    /// The app-became-active observer `activate()` registers. Main only.
    private var becameActiveObserver: NSObjectProtocol?

    /// The pending reachability check, so a burst of triggers leaves one. Main only.
    private var reachabilityCheck: Task<Void, Never>?

    /// Whether loadPersistedData() has completed in this process. The orphan
    /// GC must never run before this: a cold `.appRefresh` background launch
    /// skips onAppear (and therefore loadPersistedData), so episodes/
    /// recentEpisodes/libraryEpisodes are all empty — an ungated GC would
    /// classify every downloaded file as an orphan and mass-delete them.
    /// Main thread only (set in loadPersistedData's main-queue completion,
    /// read from handleQueueUpdate which is main-confined).
    ///
    /// Named distinctly from `YourPodsWatchApp`'s `@State hasLoadedPersistedData`
    /// (a different flag, same era) to end the duplicate-identifier confusion.
    private var persistedDataLoaded: Bool { queueLoadGate.persistedLoaded }

    /// Released by `session(_:activationDidCompleteWith:error:)`. A cold background refresh waits on it
    /// (`whenActivated`) instead of reading `activationState` right after the asynchronous `activate()`.
    private let activationGate = WatchActivationGate()

    /// Holds a queue that arrived before the saved list was applied, so the load can replay it over
    /// the saved list instead of being overwritten by it (gap1-5). Main thread only.
    private var queueLoadGate = WatchQueueLoadGate()

    /// Last context applied via refreshFromApplicationContext — skip identical
    /// re-processing on every scene activation (full queue rebuild + persistence).
    private var lastProcessedContext: NSDictionary?

    /// Downloads that finished before `loadPersistedData` applied the saved lists, by episode id
    /// (the path to link). `updateEpisodeLocalPath` has no authoritative list to link into then,
    /// and saving the half-empty in-memory ones would overwrite the real ones; the load applies
    /// these instead. Main thread only. A download that finishes in a process that never loads
    /// (a headless relaunch) is found again by the next load's Documents listing.
    private var pendingDownloadLinks: [String: String] = [:]
    
    override init() {
        super.init()
        // CRASH FIX: Do NOT call setupSession() here. When this singleton is
        // created as `private let ... = .shared` in the App struct, init() runs
        // BEFORE SwiftUI evaluates body and wires observation. WCSession.activate()
        // can deliver pending applicationContext immediately, mutating @Published
        // properties on an un-observed ObservableObject
        // → double-free / use-after-free in Combine → intermittent crash at $main().
        //
        // This is now called from activate(), invoked by onAppear.
        
        // CAROUSEL FIX: Do NOT load UserDefaults data here.
        // Synchronous JSON decoding of large queues during init() blocks
        // the main thread and can exceed the watchOS launch watchdog.
        // Data is loaded lazily via loadPersistedData() from onAppear.
        setupDownloadHandler()
    }
    
    /// Activate WCSession and register observers. Must be called from onAppear,
    /// AFTER SwiftUI's observation infrastructure is ready.
    ///
    /// **NOT from init()** — see crash fix for intermittent $main() crash.
    /// WCSession.activate() can deliver pending applicationContext immediately,
    /// and NotificationCenter observers can fire before SwiftUI is ready.
    /// Both mutate @Published properties, which causes a double-free in Combine
    /// if the ObservableObjectPublisher hasn't been wired to any subscriber.
    func activate() {
        guard !hasBeenActivated else {
            logger.debug("Already activated — skipping")
            return
        }
        hasBeenActivated = true
        setupSession()
        observeBecomingActive()
        logger.info("WatchSessionManager activated from onAppear")
    }

    /// The app became active: take a fresh look at transfers the iPhone may not finish. Registered from
    /// `activate()`, never `init()` (the crash fix there).
    private func observeBecomingActive() {
        guard becameActiveObserver == nil else { return }
        becameActiveObserver = NotificationCenter.default.addObserver(
            forName: WKApplication.didBecomeActiveNotification, object: nil, queue: .main
        ) { [weak self] _ in
            self?.scheduleReachabilityCheck()
        }
    }

    /// Asks for the reachability check, `WatchPhoneTransfer.reachabilitySettleDelay` from now; a later call replaces a
    /// pending one. Activation, a reachability change and the app becoming active call it. watchOS reports
    /// the iPhone reachable only while the app is in the foreground, so none of them gives up on the iPhone itself.
    /// Main only.
    private func scheduleReachabilityCheck() {
        reachabilityCheck?.cancel()
        reachabilityCheck = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(WatchPhoneTransfer.reachabilitySettleDelay))
            guard !Task.isCancelled else { return }
            self?.checkReachability(appActive: WKApplication.shared().applicationState == .active)
        }
    }

    /// The sweep, decided when the check fires: only while the app is active and the iPhone, read now, is out of reach.
    /// Main only.
    private func checkReachability(appActive: Bool) {
        guard WCSession.default.activationState == .activated else {
            logger.debug("⟦phone-file⟧ reachability check: the session isn't active yet; activation checks again")
            return
        }
        let reachable = WCSession.default.isReachable
        isPhoneReachable = reachable
        guard WatchPhoneTransfer.sweepsPendingTransfers(appActive: appActive, phoneReachable: reachable) else {
            logger.debug("⟦phone-file⟧ reachability check: no sweep (app active: \(appActive), iPhone reachable: \(reachable))")
            return
        }
        fallBackFromPhoneTransfers()
    }
    
    /// Load persisted data from UserDefaults. Called from onAppear (not init)
    /// to avoid blocking the main thread during app launch.
    ///
    /// CAROUSEL FIX: Decodes JSON on the background persistence queue and
    /// hops back to main. Large queues (20+ episodes with chapters) can take
    /// 200-500ms to decode — dangerously close to the 2s watchOS main-thread
    /// watchdog when combined with other init() work.
    func loadPersistedData() {
        persistenceQueue.async { [weak self] in
            let episodes = Self.decodeFromDefaults([WatchEpisode].self, key: "saved_episodes")
            let library = Self.decodeFromDefaults([WatchPodcast].self, key: "saved_library")
            let recent = Self.decodeFromDefaults([WatchEpisode].self, key: "saved_recent_episodes")
            let interval = UserDefaults.standard.object(forKey: "positionSyncInterval") as? Double
            // What is in Documents now, listed here rather than on main. A download that finished
            // while the app was not running was never linked to its episode (the lists were empty),
            // so the saved lists still say "not downloaded" next to a file that is there.
            let downloadedFiles = Self.downloadedFilenames()
            
            DispatchQueue.main.async {
                guard let self else { return }
                let pending = self.pendingDownloadLinks
                self.pendingDownloadLinks = [:]
                var episodesRelinked = false
                var recentRelinked = false
                if let episodes {
                    let linked = WatchDownloadHygiene.relink(episodes, downloadedFiles: downloadedFiles, pending: pending)
                    self.episodes = linked.episodes
                    episodesRelinked = linked.changed
                }
                if let library { self.library = library }
                if let recent {
                    let linked = WatchDownloadHygiene.relink(recent, downloadedFiles: downloadedFiles, pending: pending)
                    self.recentEpisodes = linked.episodes
                    recentRelinked = linked.changed
                }
                if let interval { self.positionSyncInterval = max(interval, 10.0) }
                // The load has actually applied — only now is the orphan GC
                // allowed to trust the in-memory lists as "everything we know".
                let heldQueue = self.queueLoadGate.persistedApplied()
                if episodesRelinked { self.saveEpisodes() }
                if recentRelinked { self.saveRecentEpisodes() }
                // A queue from the iPhone that got here first is fresher than what was just applied:
                // replay it over the saved list, which keeps the downloads and positions the saved list
                // knows, and persists and auto-downloads now that it may.
                // The replayed queue can hold an episode the saved list lacks (it came in through the
                // iPhone's context), and a download that finished in this process before the load cannot
                // reach it through the merge: it is linked as part of the replay, before auto-downloads
                // and the orphan GC look at the list.
                if let heldQueue { self.handleQueueUpdate(heldQueue, linking: (downloadedFiles, pending)) }
            }
        }
    }
    
    func setupSession() {
        // Guard: WCSession must be supported on this device
        guard WCSession.isSupported() else {
            logger.info("WCSession not supported on this device — skipping setup")
            return
        }
        // CAROUSEL FIX: Guard against duplicate activation. When watchOS
        // recreates the App struct during background wakes, init() is called
        // again. Re-activating WCSession causes undefined behavior.
        guard !sessionActivated else {
            logger.debug("WCSession already activated — skipping")
            return
        }
        sessionActivated = true
        let session = WCSession.default
        session.delegate = self
        session.activate()
        logger.debug("WCSession activation requested")
    }
    
    private func setupDownloadHandler() {
        downloadManager.onDownloadComplete = { [weak self] episodeId, localPath in
            // A request still out for this episode has its answer: the file is here (`settlePhoneRequest`).
            self?.phoneRequestsInFlight[episodeId]?.fileLanded = true
            self?.updateEpisodeLocalPath(episodeId: episodeId, localPath: localPath)
        }
    }
    
    /// Calls `handler` on the main actor once WCSession's activation callback has arrived, or after `timeout`
    /// seconds if it has not. The argument is `true` when the callback arrived; the caller still reads
    /// `activationState`, which is `.notActivated` after a timeout and can be after a failed activation.
    ///
    /// `activate()` is asynchronous, so reading `activationState` right after it (as a cold background
    /// refresh did) sees `.notActivated` and skips the work. Neither a missing nor an unpaired iPhone can
    /// stall the caller: an unsupported session and the timeout both release it at once.
    func whenActivated(timeout: TimeInterval, _ handler: @escaping @MainActor @Sendable (Bool) -> Void) {
        guard WCSession.isSupported() else {
            logger.info("WCSession not supported on this device — nothing to wait for")
            Task { @MainActor in handler(false) }
            return
        }
        if WCSession.default.activationState == .activated { activationGate.markCompleted() }
        let id = activationGate.whenCompleted { arrived in
            Task { @MainActor in handler(arrived) }
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + timeout) { [activationGate] in
            activationGate.timeOut(id)
        }
    }

    /// Re-read the latest `receivedApplicationContext` and process it.
    ///
    /// **Why this is needed:** `WCSession.didReceiveApplicationContext` fires
    /// exactly once — when the system delivers the context. If the app is
    /// suspended at delivery time, the data sits in `receivedApplicationContext`
    /// but the `@Published` properties are never updated. The UI shows stale
    /// data and appears "frozen."
    ///
    /// Call this from `scenePhase` `.active` transitions to catch up on any
    /// context that arrived during suspension.
    func refreshFromApplicationContext() {
        guard WCSession.default.activationState == .activated else {
            logger.debug("WCSession not activated — skipping context refresh")
            return
        }
        
        let context = WCSession.default.receivedApplicationContext
        guard !context.isEmpty else {
            logger.debug("No application context to refresh from")
            return
        }

        let snapshot = context as NSDictionary
        guard snapshot != lastProcessedContext else {
            logger.debug("Context unchanged since last processing — skipping")
            return
        }
        lastProcessedContext = snapshot

        logger.info("Refreshing from receivedApplicationContext on foreground resume")
        
        // Re-process using the same delegate path
        // This is safe to call redundantly — the handlers are idempotent
        // (they replace state rather than append)
        if let queue = context["queue"] as? [[String: Any]] {
            self.handleQueueUpdate(queue)
        }
        
        if let speed = context["speed"] as? Double {
            self.playbackSpeed = speed
        }
        
        if let info = context["playback_info"] as? [String: Any] {
            self.remoteTitle = info["title"] as? String ?? "Not Playing"
            self.remoteArtist = info["artist"] as? String ?? ""
            self.remoteIsPlaying = info["isPlaying"] as? Bool ?? false
            self.remoteEpisodeId = info["episodeId"] as? String
        }
        
        if let interval = context["positionSyncInterval"] as? Int {
            self.positionSyncInterval = Double(max(interval, 10))
            self.savePositionSyncInterval()
        }

        if let wifiOnly = context["wifiOnly"] as? Bool {
            self.downloadManager.updateNetworkPolicy(wifiOnly: wifiOnly)
        }

        if let fwd = context["skipForwardSeconds"] as? Int {
            self.skipForwardSeconds = fwd
            UserDefaults.standard.set(fwd, forKey: "skipForwardSeconds")
        }
        if let back = context["skipBackwardSeconds"] as? Int {
            self.skipBackwardSeconds = back
            UserDefaults.standard.set(back, forKey: "skipBackwardSeconds")
        }
        self.phoneSkipForwardSeconds = context["phoneSkipForwardSeconds"] as? Int
        self.phoneSkipBackwardSeconds = context["phoneSkipBackwardSeconds"] as? Int
    }

    /// Apply a queue payload (from applicationContext, a refresh_queue reply,
    /// or a background refresh). Main thread only.
    func applyQueueData(_ queue: [[String: Any]]) {
        handleQueueUpdate(queue)
    }

    /// Request fresh queue data from the iPhone.
    func requestQueueRefresh() {
        guard WCSession.default.isReachable else {
            logger.debug("iPhone not reachable for queue refresh")
            return
        }
        
        WCSession.default.sendMessage(
            ["command": "refresh_queue"],
            replyHandler: { [weak self] reply in
                if let queue = reply["queue"] as? [[String: Any]] {
                    // Concurrency-safety: a property-list array received from WCSession; it is
                    // never mutated after receipt and is only read inside the main-queue block below.
                    nonisolated(unsafe) let queue = queue
                    DispatchQueue.main.async {
                        self?.handleQueueUpdate(queue)
                    }
                }
            },
            errorHandler: { [self] error in
                logger.error("Queue refresh request failed: \(error.localizedDescription)")
            }
        )
    }
    
    // MARK: - On-Device Download
    
    func downloadOnWatch(episode: WatchEpisode) {
        // All downloadOnWatch call sites are explicit user taps (player,
        // remote player, library episode rows) — user origin, so the file is
        // manifest-protected from the orphan GC until explicitly deleted.
        // An explicit tap always retries, even an episode that failed this session.
        downloadManager.clearFailure(for: episode.id)
        requestEpisode(episode, origin: .user)
    }

    /// One request for an episode's file the iPhone hasn't answered yet. `token` tells this request's answer (or its
    /// timeout) from a later request's for the same episode.
    private struct PhoneRequest {
        let token: UUID
        let pending: WatchPhoneTransfer.Pending
        /// The episode's file completed (from the iPhone or a Watch download) while this request was out.
        var fileLanded = false
    }

    /// Requests sent to the iPhone and not yet settled, by episode id, so a repeat tap or queue push sends no second
    /// one. Published so a row shows the ask as it starts and settles. Main only.
    @Published private var phoneRequestsInFlight: [String: PhoneRequest] = [:]

    /// Whether a request for the episode's file is out to the iPhone and not yet answered. Main only.
    func isAskingPhone(episodeId: String) -> Bool {
        phoneRequestsInFlight[episodeId] != nil
    }

    /// Gets an episode onto the Watch, the iPhone's file first. A reachable iPhone is asked for
    /// its downloaded copy. Only "transferring" waits for it; every other answer, an error or no answer within
    /// `WatchPhoneTransfer.replyTimeout` downloads on the Watch, as does an unreachable iPhone. Main only.
    func requestEpisode(_ episode: WatchEpisode, origin: WatchDownloadManager.DownloadOrigin) {
        let episodeId = episode.id
        guard let streamUrl = episode.streamUrl else {
            logger.warning("⟦phone-file⟧ no stream address for \(episodeId): nothing to download")
            return
        }
        guard phoneRequestsInFlight[episodeId] == nil, !downloadManager.isAwaitingPhone(episodeId: episodeId),
              downloadManager.activeDownloads[episodeId] == nil, !downloadManager.isQueued(episodeId: episodeId) else {
            logger.debug("⟦phone-file⟧ \(episodeId) is already asked for, coming from the iPhone, downloading or waiting its turn")
            return
        }
        let pending = WatchPhoneTransfer.Pending(url: streamUrl, title: episode.title, origin: origin.rawValue,
                                                 feedUrl: episode.feedUrl)
        guard WCSession.default.isReachable else {
            logger.info("⟦phone-file⟧ iPhone unreachable: downloading \(episodeId) on the Watch")
            downloadManager.startDownload(episodeId: episodeId, url: streamUrl, title: episode.title,
                                          feedUrl: episode.feedUrl, origin: origin)
            return
        }
        let token = UUID()
        phoneRequestsInFlight[episodeId] = PhoneRequest(token: token, pending: pending)
        WCSession.default.sendMessage(
            ["command": WatchPhoneTransfer.requestCommand, "episodeId": episodeId, "origin": origin.rawValue],
            replyHandler: { @Sendable [weak self] reply in
                // Read off main; only the Sendable decision and status cross.
                let decision = WatchPhoneTransfer.decision(forReply: reply)
                let status = reply["status"] as? String ?? "none"
                DispatchQueue.main.async {
                    self?.settlePhoneRequest(episodeId: episodeId, token: token, decision: decision, reason: status)
                }
            },
            errorHandler: { @Sendable [weak self] error in
                let code = (error as NSError).code
                DispatchQueue.main.async {
                    self?.settlePhoneRequest(episodeId: episodeId, token: token,
                                             decision: WatchPhoneTransfer.decision(forReply: nil), reason: "error \(code)")
                }
            }
        )
        DispatchQueue.main.asyncAfter(deadline: .now() + WatchPhoneTransfer.replyTimeout) { [weak self] in
            self?.settlePhoneRequest(episodeId: episodeId, token: token,
                                     decision: WatchPhoneTransfer.decision(forReply: nil), reason: "no answer in time")
        }
    }

    /// The first of a request's answer, error and timeout settles it; the others find it settled. Main only.
    private func settlePhoneRequest(episodeId: String, token: UUID, decision: WatchPhoneTransfer.ReplyDecision,
                                    reason: String) {
        guard let request = phoneRequestsInFlight[episodeId], request.token == token else {
            if WatchPhoneTransfer.lateAnswerSendsCancel(decision) {
                // The request settled without it (a timeout, a cancel, a queue change): stop the transfer the iPhone
                // started, which nothing here tracks now.
                logger.info("⟦phone-file⟧ \(episodeId): late \(reason, privacy: .public); the iPhone is told to stop")
                sendActionDurably(["command": WatchPhoneTransfer.cancelCommand, "episodeId": episodeId])
            } else {
                logger.debug("⟦phone-file⟧ \(episodeId): late answer ignored (\(reason, privacy: .public))")
            }
            return
        }
        phoneRequestsInFlight.removeValue(forKey: episodeId)
        let pending = request.pending
        switch WatchPhoneTransfer.settleAction(decision: decision, fileLanded: request.fileLanded) {
        case .alreadyHere:
            logger.info("⟦phone-file⟧ \(episodeId): the file landed while asking (\(reason, privacy: .public))")
        case .awaitPhone:
            // Out of reach as it settles: the check gives up on the iPhone if that holds with the app active. A lowered
            // wrist reads out of reach too.
            downloadManager.beginPhoneTransfer(episodeId: episodeId, pending: pending)
            if !isPhoneReachable { scheduleReachabilityCheck() }
        case .downloadOnWatch:
            logger.info("⟦phone-file⟧ \(episodeId): the iPhone answered \(reason, privacy: .public); downloading on the Watch")
            downloadManager.startDownload(episodeId: episodeId, url: pending.url, title: pending.title,
                                          feedUrl: pending.feedUrl,
                                          origin: WatchDownloadManager.DownloadOrigin(rawValue: pending.origin) ?? .user)
        }
    }

    /// Stop waiting for the iPhone's file of the episode and download it on the Watch. A pending
    /// transfer never strands the listener: the iPhone went out of reach, or said its transfer failed. With
    /// `sendCancel` the iPhone is told durably to stop sending; whichever copy lands first wins. Main only.
    private func fallBackToWatchDownload(episodeId: String, sendCancel: Bool) {
        // Decided before anything leaves the wait: a low battery never ends a wait the iPhone may still answer, nor sends
        // the cancel. `sendCancel` is exactly "the iPhone may still send it": the sweep's case.
        let action = WatchPhoneTransfer.fallbackAction(phoneStillSending: sendCancel,
                                                       canDownloadOnWatch: downloadManager.batteryAllowsDownload)
        guard action != .keepWaiting else {
            logger.info("⟦phone-file⟧ \(episodeId): battery too low to download on the Watch; still waiting for the iPhone")
            return
        }
        // Also a request whose "transferring" may not be here yet: the iPhone can fail its transfer that fast.
        let inFlight = phoneRequestsInFlight.removeValue(forKey: episodeId)?.pending
        guard let pending = downloadManager.phoneTransfers[episodeId] ?? inFlight else {
            logger.debug("⟦phone-file⟧ \(episodeId): nothing pending to fall back from")
            return
        }
        downloadManager.endPhoneTransfer(episodeId: episodeId)
        if sendCancel {
            sendActionDurably(["command": WatchPhoneTransfer.cancelCommand, "episodeId": episodeId])
        }
        logger.info("⟦phone-file⟧ \(episodeId): downloading on the Watch instead (cancel sent: \(sendCancel))")
        downloadManager.startDownload(episodeId: episodeId, url: pending.url, title: pending.title,
                                      feedUrl: pending.feedUrl,
                                      origin: WatchDownloadManager.DownloadOrigin(rawValue: pending.origin) ?? .user)
    }

    /// Every pending transfer falls back to a Watch download: the iPhone is out of reach. Main only.
    private func fallBackFromPhoneTransfers() {
        let waiting = downloadManager.phoneTransfers.keys.sorted()
        guard !waiting.isEmpty else {
            logger.debug("⟦phone-file⟧ iPhone unreachable: no pending transfers to fall back from")
            return
        }
        logger.info("⟦phone-file⟧ iPhone unreachable: \(waiting.count) pending transfers download on the Watch")
        for episodeId in waiting {
            fallBackToWatchDownload(episodeId: episodeId, sendCancel: true)
        }
    }

    /// Stop the iPhone's transfer of an episode the Watch no longer wants: the listener cancelled, or a queue
    /// auto-download left the queue. Main only.
    private func abandonPhoneTransfer(episodeId: String) {
        let wasAsking = phoneRequestsInFlight.removeValue(forKey: episodeId) != nil
        guard wasAsking || downloadManager.isAwaitingPhone(episodeId: episodeId) else {
            logger.debug("⟦phone-file⟧ \(episodeId): nothing asked of the iPhone to cancel")
            return
        }
        downloadManager.endPhoneTransfer(episodeId: episodeId)
        sendActionDurably(["command": WatchPhoneTransfer.cancelCommand, "episodeId": episodeId])
        logger.info("⟦phone-file⟧ \(episodeId): no longer wanted; the iPhone is told to stop")
    }

    func cancelOnWatchDownload(episodeId: String) {
        downloadManager.cancelDownload(episodeId: episodeId)
        abandonPhoneTransfer(episodeId: episodeId)
    }
    
    /// What the episode's download control shows. The ask of the iPhone and a download
    /// waiting its turn count as a download just started, so a tap is never followed by a silent screen. Main only.
    func downloadRowState(for episode: WatchEpisode) -> WatchDownloadHygiene.RowState {
        WatchDownloadHygiene.rowState(
            hasLocalFile: episode.localPath != nil,
            progress: WatchDownloadHygiene.displayedProgress(
                real: downloadManager.activeDownloads[episode.id],
                askInFlight: isAskingPhone(episodeId: episode.id),
                queued: downloadManager.isQueued(episodeId: episode.id)),
            awaitingPhone: downloadManager.isAwaitingPhone(episodeId: episode.id),
            failure: downloadManager.failures[episode.id])
    }
    
    /// Link a completed download into every list that might display the
    /// episode. Previously this only searched `episodes` (the queue), so
    /// Library and Recently-Updated downloads never got their localPath —
    /// the download completed but the episode still showed as not-downloaded.
    private func updateEpisodeLocalPath(episodeId: String, localPath: String) {
        // Until the saved lists have loaded, `episodes` and `recentEpisodes` are not the user's
        // lists (a headless relaunch has none), and saving them would overwrite the real ones.
        // Hold the link; the load applies it.
        let listsLoaded = persistedDataLoaded
        if !listsLoaded {
            pendingDownloadLinks[episodeId] = localPath
        }
        var linked = false
        if let index = episodes.firstIndex(where: { $0.id == episodeId }) {
            episodes[index] = episodes[index].with(localPath: localPath)
            if listsLoaded { saveEpisodes() }
            linked = true
        }
        if let recentIndex = recentEpisodes.firstIndex(where: { $0.id == episodeId }) {
            recentEpisodes[recentIndex] = recentEpisodes[recentIndex].with(localPath: localPath)
            if listsLoaded { saveRecentEpisodes() }
            linked = true
        }
        for (feedUrl, feedEpisodes) in libraryEpisodes {
            if let i = feedEpisodes.firstIndex(where: { $0.id == episodeId }) {
                libraryEpisodes[feedUrl]?[i] = feedEpisodes[i].with(localPath: localPath)
                linked = true
            }
        }
        if linked {
            logger.info("Linked download to episode \(episodeId): \(localPath)")
        } else if !listsLoaded {
            logger.info("Download for \(episodeId) finished before the saved lists loaded — link held for the load")
        } else {
            logger.debug("Download completed for \(episodeId) but it is not in any current list")
        }
    }
    
    /// Rows built from the iPhone's reply or a feed read start with no `localPath`, so a download
    /// the user finished showed as not downloaded again (and hid its Delete control) the next time
    /// the list was rebuilt, headless relaunch or not. The completed-download manifest names those
    /// files. Main thread only.
    private func withKnownDownloads(_ episodes: [WatchEpisode]) -> [WatchEpisode] {
        WatchDownloadHygiene.relink(episodes, downloadedFiles: downloadManager.completedUserDownloadFilenames()).episodes
    }

    // MARK: - Delete Downloaded File
    
    func deleteLocalFile(for episode: WatchEpisode) {
        guard let localPath = episode.localPath else { return }
        
        let fileManager = FileManager.default
        let documentsURL = fileManager.urls(for: .documentDirectory, in: .userDomainMask)[0]
        let fileURL = documentsURL.appendingPathComponent(localPath)
        
        do {
            if fileManager.fileExists(atPath: fileURL.path) {
                try fileManager.removeItem(at: fileURL)
                logger.info("Deleted local file: \(localPath)")
            }
            
            // Clear localPath everywhere it was linked (queue, recently-updated,
            // library) — mirrors updateEpisodeLocalPath's linking so a deleted
            // file doesn't leave a stale "downloaded" state in another list.
            if let index = episodes.firstIndex(where: { $0.id == episode.id }) {
                episodes[index] = episodes[index].with(localPath: nil)
                saveEpisodes()
            }
            if let recentIndex = recentEpisodes.firstIndex(where: { $0.id == episode.id }) {
                recentEpisodes[recentIndex] = recentEpisodes[recentIndex].with(localPath: nil)
                saveRecentEpisodes()
            }
            for (feedUrl, feedEpisodes) in libraryEpisodes {
                if let i = feedEpisodes.firstIndex(where: { $0.id == episode.id }) {
                    libraryEpisodes[feedUrl]?[i] = feedEpisodes[i].with(localPath: nil)
                }
            }

            downloadManager.completedDownloads.remove(episode.id)
            // Explicit user delete — drop the manifest protection so the file
            // (already removed above) can't be resurrected as "referenced".
            downloadManager.removeCompletedDownloadRecord(for: episode.id)
        } catch {
            logger.error("Failed to delete local file: \(error.localizedDescription)")
        }
    }
    
    // MARK: - Persistence
    //
    // CAROUSEL FIX: All save methods now dispatch to a background queue
    // with 0.5s debouncing. Rapid queue updates from iPhone are coalesced
    // into a single write, keeping the main thread free for UI.
    
    private func loadEpisodes() {
        if let data = UserDefaults.standard.data(forKey: "saved_episodes"),
           let saved = try? JSONDecoder().decode([WatchEpisode].self, from: data) {
            self.episodes = saved
        }
    }
    
    private func saveEpisodes() {
        saveEpisodesWorkItem?.cancel()
        let snapshot = episodes  // Capture current value on main thread
        let workItem = DispatchWorkItem {
            if let data = try? JSONEncoder().encode(snapshot) {
                UserDefaults.standard.set(data, forKey: "saved_episodes")
            }
        }
        saveEpisodesWorkItem = workItem
        persistenceQueue.asyncAfter(deadline: .now() + 0.5, execute: workItem)
    }
    
    private func loadRecentEpisodes() {
        if let data = UserDefaults.standard.data(forKey: "saved_recent_episodes"),
           let saved = try? JSONDecoder().decode([WatchEpisode].self, from: data) {
            self.recentEpisodes = saved
        }
    }
    
    private func saveRecentEpisodes() {
        saveRecentWorkItem?.cancel()
        let snapshot = recentEpisodes
        let workItem = DispatchWorkItem {
            if let data = try? JSONEncoder().encode(snapshot) {
                UserDefaults.standard.set(data, forKey: "saved_recent_episodes")
            }
        }
        saveRecentWorkItem = workItem
        persistenceQueue.asyncAfter(deadline: .now() + 0.5, execute: workItem)
    }
    
    private func getDocumentsDirectory() -> URL {
        return FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
    }
    
    private func loadPositionSyncInterval() {
        if let saved = UserDefaults.standard.object(forKey: "positionSyncInterval") as? Double {
            self.positionSyncInterval = max(saved, 10.0)
        }
    }
    
    /// Decode a Codable type from UserDefaults on any thread.
    /// Used by loadPersistedData() to decode off-main-thread.
    private static func decodeFromDefaults<T: Decodable>(_ type: T.Type, key: String) -> T? {
        guard let data = UserDefaults.standard.data(forKey: key) else { return nil }
        return try? JSONDecoder().decode(type, from: data)
    }
    
    /// Filenames in the Documents directory (the downloaded audio and the diagnostic log alike).
    /// Safe on any thread.
    private static func downloadedFilenames() -> Set<String> {
        let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        return Set((try? FileManager.default.contentsOfDirectory(atPath: docs.path)) ?? [])
    }

    private func savePositionSyncInterval() {
        UserDefaults.standard.set(positionSyncInterval, forKey: "positionSyncInterval")
    }
    
    // MARK: - WCSessionDelegate
    
    func session(_ session: WCSession, activationDidCompleteWith activationState: WCSessionActivationState, error: Error?) {
        logger.info("Watch Session activated: \(activationState.rawValue)")
        // Released whatever the outcome: a waiter reads `activationState` afterwards and falls back to
        // "no iPhone" itself, so a failed activation does not make it wait out its timeout.
        activationGate.markCompleted()
        DispatchQueue.main.async {
            self.isPhoneReachable = WCSession.default.isReachable
            // Transfers still pending from before a relaunch must not wait for an iPhone that isn't there. Only
            // the check decides that, with the app active: a background launch reads unreachable with the iPhone right
            // there.
            self.scheduleReachabilityCheck()
        }
    }

    func sessionReachabilityDidChange(_ session: WCSession) {
        DispatchQueue.main.async {
            self.isPhoneReachable = WCSession.default.isReachable
            // A lowered wrist reads unreachable too: the check decides, with the app active.
            self.scheduleReachabilityCheck()
        }
    }

    // Handle Application Context (Queue List Updates & Playback Info)
    func session(_ session: WCSession, didReceiveApplicationContext applicationContext: [String : Any]) {
        // Concurrency-safety: a property-list dictionary received from WCSession; it is never
        // mutated after receipt and is only read inside the main-queue block below, then kept
        // as the immutable lastProcessedContext snapshot.
        nonisolated(unsafe) let applicationContext = applicationContext
        DispatchQueue.main.async {
            // Handle Queue
            if let queue = applicationContext["queue"] as? [[String: Any]] {
                self.handleQueueUpdate(queue)
            }
            
            // Handle Speed
            if let speed = applicationContext["speed"] as? Double {
                self.playbackSpeed = speed
            }

            // Handle Playback Info
            if let info = applicationContext["playback_info"] as? [String: Any] {
                self.remoteTitle = info["title"] as? String ?? "Not Playing"
                self.remoteArtist = info["artist"] as? String ?? ""
                self.remoteIsPlaying = info["isPlaying"] as? Bool ?? false
                self.remoteEpisodeId = info["episodeId"] as? String
            }
            
            // Handle position sync interval setting from iPhone
            if let interval = applicationContext["positionSyncInterval"] as? Int {
                self.positionSyncInterval = Double(max(interval, 10))
                self.savePositionSyncInterval()
            }
            
            // Handle WiFi-only setting — push to download manager
            if let wifiOnly = applicationContext["wifiOnly"] as? Bool {
                self.downloadManager.updateNetworkPolicy(wifiOnly: wifiOnly)
            }

            // Handle skip-interval parity settings from iPhone
            if let fwd = applicationContext["skipForwardSeconds"] as? Int {
                self.skipForwardSeconds = fwd
                UserDefaults.standard.set(fwd, forKey: "skipForwardSeconds")
            }
            if let back = applicationContext["skipBackwardSeconds"] as? Int {
                self.skipBackwardSeconds = back
                UserDefaults.standard.set(back, forKey: "skipBackwardSeconds")
            }
            self.phoneSkipForwardSeconds = applicationContext["phoneSkipForwardSeconds"] as? Int
            self.phoneSkipBackwardSeconds = applicationContext["phoneSkipBackwardSeconds"] as? Int

            // Mark this payload as processed so a subsequent scene activation
            // (which re-reads receivedApplicationContext) skips it as unchanged.
            self.lastProcessedContext = applicationContext as NSDictionary
        }
    }

    // Handle incoming messages (library data, episodes)
    func session(_ session: WCSession, didReceiveMessage message: [String : Any]) {
        // Concurrency-safety: a property-list dictionary received from WCSession; it is
        // never mutated after receipt and is only read inside the main-queue block below.
        nonisolated(unsafe) let message = message
        DispatchQueue.main.async {
            // Handle Library
            if let libraryData = message["library"] as? [[String: Any]] {
                self.handleLibraryUpdate(libraryData.compactMap(WatchWireFormat.decodeLibraryItem))
            }
            
            // Handle Episodes for a specific feed
            if let episodesData = message["episodes_for_feed"] as? [String: Any],
               let feedUrl = episodesData["feedUrl"] as? String,
               let episodes = episodesData["episodes"] as? [[String: Any]] {
                self.handleEpisodesForFeed(feedUrl: feedUrl, episodesData: episodes)
            }
            
            // Handle Recently Updated episodes
            if let recentData = message["recent_episodes"] as? [[String: Any]] {
                self.handleRecentEpisodes(recentData)
            }
        }
    }

    /// Queued transfers from the iPhone: its set of feed logins, and durable commands.
    func session(_ session: WCSession, didReceiveUserInfo userInfo: [String: Any] = [:]) {
        if let set = WatchWireFormat.decodeFeedCredentials(userInfo) {
            logger.notice("⟦watch-logins⟧ received a feed login set: \(set.items.count) items, version \(set.version)")
            // Keychain writes stay off the main queue (the watchdog). The store ignores a set older than the last
            // one applied; an empty set is a real answer and removes every login.
            persistenceQueue.async {
                // A set refused as not newer changed no login (the store logs it), so it clears nothing.
                guard WatchFeedCredentialStore.shared.replaceAll(with: set) else { return }
                DispatchQueue.main.async { self.downloadManager.forgetNeedsPhoneFailures() }
            }
        } else if userInfo[WatchWireFormat.feedCredentialsKey] != nil {
            // Never applied as an empty set: that would remove every login.
            logger.error("⟦watch-logins⟧ ignored a feed login set that could not be read")
        }

        if let command = userInfo["command"] as? String {
            if command == WatchPhoneTransfer.failedCommand, let episodeId = userInfo["episodeId"] as? String {
                // The iPhone couldn't send its file: download it here. Nothing to cancel, the iPhone already gave up.
                logger.info("⟦phone-file⟧ the iPhone couldn't send \(episodeId)")
                DispatchQueue.main.async { self.fallBackToWatchDownload(episodeId: episodeId, sendCancel: false) }
            } else {
                logger.debug("Ignored a queued command from the iPhone: \(command, privacy: .public)")
            }
        }
    }

    func sendRemoteCommand(_ command: String) {
        guard WCSession.default.isReachable else { return }
        WCSession.default.sendMessage(["command": command], replyHandler: nil) { [self] error in
            logger.error("Error sending command: \(error.localizedDescription)")
        }
    }
    
    func sendPlayQueue() {
        guard WCSession.default.isReachable else { return }
        WCSession.default.sendMessage(["command": "playQueue"], replyHandler: nil) { [self] error in
            logger.error("Error sending playQueue: \(error.localizedDescription)")
        }
    }
    
    func sendPlayLatest(podcastName: String) {
        guard WCSession.default.isReachable else { return }
        WCSession.default.sendMessage([
            "command": "playLatest",
            "podcastName": podcastName
        ], replyHandler: nil) { [self] error in
            logger.error("Error sending playLatest: \(error.localizedDescription)")
        }
    }
    
    /// Outstanding queued progress transfer per episode. Superseding a position
    /// must only cancel THIS episode's pending transfer — a single shared slot
    /// cancelled the previous episode's final position during offline
    /// multi-episode listening.
    private var progressTransfers: [String: WCSessionUserInfoTransfer] = [:]

    func sendProgress(episodeId: String, position: Int) {
        let feedUrl = feedCheckSources[episodeId]
        let sentAt = Date().timeIntervalSince1970
        let payload = WatchWireFormat.encodeAction(
            .updateProgress, episodeId: episodeId, position: position,
            sentAt: sentAt, feedUrl: feedUrl)
        if WCSession.default.isReachable {
            WCSession.default.sendMessage(payload, replyHandler: nil) { [weak self] error in
                // Live send failed — fall back to the durable channel.
                self?.logger.error("Progress send failed, queueing transfer: \(error.localizedDescription)")
                // The hop carries only Sendable values; encodeAction is pure, so rebuilding
                // the payload from them queues exactly the dictionary that was just sent.
                DispatchQueue.main.async {
                    self?.queueProgressTransfer(
                        WatchWireFormat.encodeAction(
                            .updateProgress, episodeId: episodeId, position: position,
                            sentAt: sentAt, feedUrl: feedUrl),
                        episodeId: episodeId)
                }
            }
        } else {
            queueProgressTransfer(payload, episodeId: episodeId)
        }
    }

    private func queueProgressTransfer(_ payload: [String: Any], episodeId: String) {
        progressTransfers[episodeId]?.cancel()
        progressTransfers[episodeId] = WCSession.default.transferUserInfo(payload)
    }

    /// Send an action durably: live message when reachable (with durable
    /// fallback on error), queued transfer otherwise. Action transfers are
    /// never cancelled/superseded.
    private func sendActionDurably(_ payload: [String: Any]) {
        if WCSession.default.isReachable {
            WCSession.default.sendMessage(payload, replyHandler: nil) { [weak self] error in
                self?.logger.error("Action send failed, queueing transfer: \(error.localizedDescription)")
                _ = WCSession.default.transferUserInfo(payload)
            }
        } else {
            _ = WCSession.default.transferUserInfo(payload)
        }
    }

    func markAsPlayed(for episodeId: String) {
        logger.info("Requesting mark as played for \(episodeId)")
        sendActionDurably(WatchWireFormat.encodeAction(
            .markAsPlayed, episodeId: episodeId, position: nil,
            sentAt: Date().timeIntervalSince1970, feedUrl: feedCheckSources[episodeId]))
        DispatchQueue.main.async {
            self.episodes.removeAll(where: { $0.id == episodeId })
            self.saveEpisodes()
        }
    }

    func removeFromQueue(for episodeId: String) {
        logger.info("Requesting remove from queue for \(episodeId)")
        sendActionDurably(WatchWireFormat.encodeAction(
            .removeFromQueue, episodeId: episodeId, position: nil,
            sentAt: Date().timeIntervalSince1970))
        DispatchQueue.main.async {
            self.episodes.removeAll(where: { $0.id == episodeId })
            self.saveEpisodes()
        }
    }

    /// - Parameter downloads: files known to be on disk and completions held for the load (see
    ///   `WatchDownloadHygiene.relink`), for the replay after the load; nil everywhere else.
    private func handleQueueUpdate(_ queueData: [[String: Any]], linking downloads: (files: Set<String>, pending: [String: String])? = nil) {
        // Parse+merge delegated to WatchQueueMerger — decodes
        // via WatchWireFormat.decodeQueueItem (the single source of truth) and
        // preserves watch-local state from the existing queue. A newly queued episode can
        // already have a user download from Library or Recently Updated. Read the manifest
        // only when there are new rows, then match those rows by their exact episode IDs.
        var completedUserDownloads: [String: String]?
        var newEpisodes = WatchQueueMerger.merge(rawQueue: queueData, existing: self.episodes) { episodeId in
            if completedUserDownloads == nil {
                completedUserDownloads = downloadManager.completedUserDownloads()
            }
            return completedUserDownloads?[episodeId]
        }
        if let downloads {
            newEpisodes = WatchDownloadHygiene.relink(newEpisodes, downloadedFiles: downloads.files, pending: downloads.pending).episodes
        }

        self.episodes = newEpisodes

        // A queue auto-download follows queue membership: the iPhone stops sending one that left the queue.
        // A queue request still out counts too: abandoning settles it, so a late "transferring" sends the cancel.
        for episodeId in WatchPhoneTransfer.transfersToAbandon(
            pending: downloadManager.phoneTransfers.merging(phoneRequestsInFlight.mapValues(\.pending),
                                                            uniquingKeysWith: { pending, _ in pending }),
            queueIds: Set(newEpisodes.map(\.id))) {
            abandonPhoneTransfer(episodeId: episodeId)
        }

        // Cold-launch gate: on a cold `.appRefresh` background launch, onAppear (and
        // therefore loadPersistedData) never ran, so `existing` above was empty
        // and WatchQueueMerger had nothing to preserve localPath from — every
        // merged episode's localPath is nil. Persisting that now would
        // overwrite the good on-disk "saved_episodes" list with a
        // localPath-stripped one, and auto-downloading over it would re-fetch
        // files that already exist on disk, over the radio, on every
        // background wake. Skip both; the gate holds this queue, and the later
        // load (loadPersistedData) restores the authoritative list and its
        // localPaths, then replays the held queue over it. In-memory `episodes` above and everything below (orphan
        // GC — which self-gates on the same flag — and the complication
        // write) still run unconditionally so the queue UI/complication
        // reflect the fresh data immediately.
        if queueLoadGate.queueArrived(queueData) {
            self.saveEpisodes()

            // Auto-download episodes flagged for it
            self.processAutoDownloads(queueData)
        } else {
            logger.debug("Skipping persistence/auto-downloads — persisted data not loaded; queue held for the load to replay")
        }

        // Episodes leaving the queue (e.g. marked played, removed) can leave
        // their downloaded file behind with nothing referencing it anymore.
        self.collectOrphanedDownloads()

        let upNext = newEpisodes.first(where: { $0.id != WatchAudioManager.shared.currentEpisode?.id })
        WatchComplicationRefresher.update { data in
            data.queueCount = newEpisodes.count
            data.upNextTitle = upNext?.title
            data.upNextPodcast = upNext?.album
        }
    }

    /// Delete audio files no list references and no download is producing.
    ///
    /// Referenced = loaded-list localPaths ∪ current episode ∪ in-flight
    /// registry ∪ user-download manifest. Semantics: queue auto-downloads
    /// follow queue membership; user-initiated downloads never silently
    /// vanish (explicit delete only).
    private func collectOrphanedDownloads() {
        // Cold-launch gate: on a cold `.appRefresh` background launch, onAppear (and
        // therefore loadPersistedData) never ran — the in-memory lists are
        // empty, NOT authoritative. Running the GC then would delete every
        // downloaded file. Called from handleQueueUpdate (main-confined),
        // matching where the flag is set.
        guard persistedDataLoaded else {
            logger.debug("Skipping orphan GC — persisted data not loaded")
            return
        }
        persistenceQueue.async { [weak self] in
            guard let self else { return }
            let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
            guard let files = try? FileManager.default.contentsOfDirectory(atPath: docs.path) else {
                self.logger.warning("Orphan GC skipped — could not list Documents directory")
                return
            }

            var referenced = Set<String>()
            DispatchQueue.main.sync {
                referenced.formUnion(self.episodes.compactMap(\.localPath))
                referenced.formUnion(self.recentEpisodes.compactMap(\.localPath))
                for eps in self.libraryEpisodes.values { referenced.formUnion(eps.compactMap(\.localPath)) }
                if let current = WatchAudioManager.shared.currentEpisode?.localPath { referenced.insert(current) }
                // User-initiated downloads: libraryEpisodes is never
                // persisted and the other lists may not mention the episode,
                // so the persistent manifest is what keeps a user's download
                // alive across relaunches. Manifest access is main-confined.
                referenced.formUnion(self.downloadManager.completedUserDownloadFilenames())
                // A file the iPhone is sending lands under its episode's name before it is linked anywhere.
                referenced.formUnion(self.downloadManager.phoneTransfers.keys.map(WatchDownloadHygiene.filename(forEpisodeId:)))
            }
            let registry = (UserDefaults.standard.dictionary(forKey: "watch_download_registry") as? [String: String]) ?? [:]
            referenced.formUnion(registry.values)   // in-flight downloads

            var deleted = Set<String>()
            for orphan in WatchDownloadHygiene.orphans(existingFiles: files, referenced: referenced) {
                try? FileManager.default.removeItem(at: docs.appendingPathComponent(orphan))
                self.logger.info("Removed orphaned download: \(orphan)")
                deleted.insert(orphan)
            }
            if !deleted.isEmpty {
                // Manifest writes are main-confined — hop before mutating.
                DispatchQueue.main.async {
                    self.downloadManager.removeManifestEntries(pointingTo: deleted)
                }
            }
        }
    }

    private func processAutoDownloads(_ queueData: [[String: Any]]) {
        for item in queueData {
            guard let autoDownload = item["autoDownload"] as? Bool, autoDownload,
                  let id = item["id"] as? String,
                  item["url"] is String else { continue }
            // The merged row: handleQueueUpdate set `episodes` from this queue just before.
            guard let episode = episodes.first(where: { $0.id == id }) else {
                logger.debug("Auto-download skipped for \(id): not in the merged queue")
                continue
            }

            // Skip if already downloaded, downloading, finished this session, failed this session
            // (a failure is not retried on every queue push), coming from the iPhone, or waiting its turn.
            guard WatchDownloadHygiene.shouldStartAutoDownload(
                hasLocalFile: episode.localPath != nil,
                isActive: downloadManager.activeDownloads[id] != nil,
                completedThisSession: downloadManager.completedDownloads.contains(id),
                failedThisSession: downloadManager.failedDownloads.contains(id),
                awaitingPhone: downloadManager.isAwaitingPhone(episodeId: id),
                queued: downloadManager.isQueued(episodeId: id)) else {
                if downloadManager.isQueued(episodeId: id) {
                    logger.debug("Auto-download skipped for \(id): already waiting its turn")
                }
                continue
            }

            // Network policy (wifiOnly) is enforced per-task via
            // URLRequest.allowsCellularAccess in WatchDownloadManager.startDownload().
            // No manual NWPathMonitor check needed.

            logger.info("Starting auto-download for \(episode.title)")
            requestEpisode(episode, origin: .queue)
        }
    }
    
    // MARK: - Library
    
    private func handleLibraryUpdate(_ items: [WatchWireFormat.LibraryItem]) {
        let newLibrary = items.map { item in
            WatchPodcast(id: item.feedUrl, title: item.title, feedUrl: item.feedUrl,
                         artUri: item.artUri, author: item.author, privacyMode: item.privacyMode,
                         folderId: item.folderId, folderName: item.folderName, folderOrder: item.folderOrder)
        }
        guard newLibrary != library else {
            logger.debug("Library unchanged: \(newLibrary.count) podcasts")
            return
        }
        self.library = newLibrary
        self.saveLibrary()
        logger.info("Library updated: \(newLibrary.count) podcasts")
    }
    
    private func handleEpisodesForFeed(feedUrl: String, episodesData: [[String: Any]]) {
        // An iPhone build from before the payload carried podcast artwork still
        // gets a fallback: the library entry already has it.
        let libraryArt = library.first(where: { $0.feedUrl == feedUrl })?.artUri
        var episodes: [WatchEpisode] = []
        for item in episodesData {
            guard let decoded = WatchWireFormat.decodeEpisodeListItem(item) else { continue }
            episodes.append(WatchEpisode(
                id: decoded.guid,
                title: decoded.title,
                album: "",
                artist: "",
                duration: decoded.duration,
                localPath: nil,
                streamUrl: decoded.audioUrl,
                artUri: decoded.imageUrl,
                isAvailableOnPhone: false,
                chapters: nil,
                position: 0,
                podcastArtUri: decoded.podcastImageUrl ?? WatchWireFormat.nonEmpty(libraryArt),
                // The rows don't carry their feed: it is the one the Watch asked for.
                feedUrl: feedUrl))
        }
        self.libraryEpisodes[feedUrl] = withKnownDownloads(episodes)
        self.episodeRequestFailed.remove(feedUrl)
        // The iPhone's list replaces a feed check's rows, and ends a check still running.
        feedCheckTasks.removeValue(forKey: feedUrl)?.cancel()
        feedCheckState[feedUrl] = nil
        logger.info("Got \(episodes.count) episodes for feed \(feedUrl)")
    }
    
    /// Ask the iPhone for the podcast list. Called from view callbacks (main thread).
    ///
    /// The iPhone answers in the reply, so a request that is lost or never answered reaches the
    /// error handler and the Library screen can offer a retry instead of waiting forever.
    func requestLibrary() {
        guard libraryLoadState != .loading else {
            logger.debug("Library request skipped (one is already in flight)")
            return
        }
        guard WCSession.default.isReachable else {
            logger.debug("iPhone not reachable for library request")
            libraryLoadState = .failed
            return
        }
        libraryLoadState = .loading
        WCSession.default.sendMessage(
            ["command": "request_library"],
            replyHandler: { [self] reply in
                // Concurrency-safety: a property-list dictionary received from WCSession; it is
                // never mutated after receipt and is only read inside the main-queue block below.
                nonisolated(unsafe) let reply = reply
                // The reply handler arrives on a non-main queue — hop before mutating @Published.
                DispatchQueue.main.async {
                    switch WatchWireFormat.decodeLibraryReply(reply) {
                    case .library(let items):
                        self.handleLibraryUpdate(items)
                        self.libraryLoadState = .idle
                    case .sentSeparately:
                        // The library follows as its own message, handled in didReceiveMessage.
                        self.logger.debug("Library reply has no library (older iPhone build); waiting for its message")
                        self.libraryLoadState = .idle
                    case .unavailable:
                        self.logger.error("Library request not answered: \(reply["status"] as? String ?? "no status", privacy: .public)")
                        self.libraryLoadState = .failed
                    }
                }
            },
            errorHandler: { [self] error in
                logger.error("Library request failed: \(error.localizedDescription)")
                // errorHandler arrives on a non-main queue — hop before mutating @Published.
                DispatchQueue.main.async {
                    self.libraryLoadState = .failed
                }
            }
        )
    }
    
    func requestEpisodes(feedUrl: String) {
        guard WCSession.default.isReachable else {
            logger.debug("iPhone not reachable for episodes request")
            return
        }
        // Called from view callbacks (main thread) — reset any previous failure
        // for this feed so the view returns to its loading state.
        episodeRequestFailed.remove(feedUrl)
        WCSession.default.sendMessage(
            ["command": "request_episodes", "feedUrl": feedUrl],
            replyHandler: nil,
            errorHandler: { [self] error in
                logger.error("Episodes request failed: \(error.localizedDescription)")
                // errorHandler arrives on a non-main queue — hop before mutating @Published.
                DispatchQueue.main.async {
                    self.episodeRequestFailed.insert(feedUrl)
                }
            }
        )
    }

    /// Read the newest episodes from the podcast's own feed. Called from the episode screen's
    /// Check Feed button (main thread), only when the iPhone did not answer.
    func checkFeed(for podcast: WatchPodcast) {
        let feedUrl = podcast.feedUrl
        guard feedCheckState[feedUrl] != .checking else {
            logger.debug("Feed check skipped (one is already running)")
            return
        }
        feedCheckState[feedUrl] = .checking
        feedCheckTasks[feedUrl] = Task { @MainActor [weak self] in
            // The feed's login copied from the iPhone, if any. Keychain reads stay off the
            // main queue (the watchdog).
            let credential = await Task.detached(operation: {
                WatchFeedCredentialStore.shared.credential(forFeedUrl: feedUrl)
            }).value
            let outcome = await WatchFeedFetcher.check(feedUrl: feedUrl, credential: credential)
            guard let self, !Task.isCancelled else { return }
            self.feedCheckTasks[feedUrl] = nil
            self.applyFeedCheck(outcome, for: podcast)
        }
    }

    /// The episode screen went away: stop a running check and forget a result that showed no
    /// episodes. Episodes a check found stay until the iPhone's list replaces them, and so does the
    /// way to check their feed again: a re-check cut short or failed falls back to `.found`.
    func endFeedCheck(feedUrl: String) {
        feedCheckTasks.removeValue(forKey: feedUrl)?.cancel()
        guard feedCheckState[feedUrl] != nil else { return }
        // A check state next to a non-empty list means a check filled it: the iPhone's list clears
        // the state, and a check never writes an empty list.
        feedCheckState[feedUrl] = libraryEpisodes[feedUrl]?.isEmpty == false ? .found : nil
    }

    private func applyFeedCheck(_ outcome: WatchFeedCheck.Outcome, for podcast: WatchPodcast) {
        let feedUrl = podcast.feedUrl
        switch outcome {
        case .episodes(let items):
            // The iPhone's list clears the state (handleEpisodesForFeed, main queue, as is this),
            // so anything but `.checking` means it answered while the check ran; its list wins.
            // Not `libraryEpisodes[feedUrl] == nil`: a re-check runs over a list a check filled.
            guard feedCheckState[feedUrl] == .checking else {
                logger.info("Feed check result dropped: the iPhone's list arrived first")
                return
            }
            // A re-check keeps a found episode's download: `updateEpisodeLocalPath` linked it into
            // the rows this replaces, and the row, Delete and playback read only `localPath`.
            let previous = libraryEpisodes[feedUrl] ?? []
            libraryEpisodes[feedUrl] = withKnownDownloads(items.map { item in
                WatchEpisode(id: item.guid, title: item.title, album: "", artist: "",
                             duration: item.durationSeconds ?? 0,
                             localPath: previous.first(where: { $0.id == item.guid })?.localPath,
                             // Read from the feed itself, so the Watch applies the show's P3 setting.
                             streamUrl: WatchWireFormat.playableURL(item.audioUrl, privacyMode: podcast.privacyMode ?? false),
                             artUri: item.imageUrl, isAvailableOnPhone: false, chapters: nil, position: 0,
                             pubDate: item.pubDate, podcastArtUri: WatchWireFormat.nonEmpty(podcast.artUri),
                             feedUrl: feedUrl)
            })
            for item in items { feedCheckSources[item.guid] = feedUrl }
            feedCheckState[feedUrl] = .found
            // Not the feed URL: a check now reads protected feeds too, whose URLs stay out of logs.
            logger.info("Feed check found \(items.count) episodes")
        case .noneFound:
            // Never write an empty list here: that would read as "no episodes on your iPhone".
            // A re-check that finds nothing keeps the episodes an earlier check found.
            feedCheckState[feedUrl] = .noneFound
        case .needsPhone:
            feedCheckState[feedUrl] = .needsPhone
        case .failed:
            feedCheckState[feedUrl] = .failed
        }
    }
    
    // MARK: - Recently Updated
    
    func requestRecentEpisodes() {
        guard WCSession.default.isReachable else {
            logger.debug("iPhone not reachable for recent episodes request")
            return
        }
        WCSession.default.sendMessage(
            ["command": "request_recent_episodes"],
            replyHandler: nil,
            errorHandler: { [self] error in
                logger.error("Recent episodes request failed: \(error.localizedDescription)")
            }
        )
    }
    
    private func handleRecentEpisodes(_ episodesData: [[String: Any]]) {
        var episodes: [WatchEpisode] = []
        let dateFormatter = ISO8601DateFormatter()
        
        for item in episodesData {
            guard let decoded = WatchWireFormat.decodeEpisodeListItem(item) else { continue }

            var pubDate: Date? = nil
            if let dateStr = item["pubDate"] as? String {
                pubDate = dateFormatter.date(from: dateStr)
            }

            let episode = WatchEpisode(
                id: decoded.guid,
                title: decoded.title,
                album: item["podcastTitle"] as? String ?? "",
                artist: item["podcastTitle"] as? String ?? "",
                duration: decoded.duration,
                localPath: nil,
                streamUrl: decoded.audioUrl,
                artUri: decoded.imageUrl,
                isAvailableOnPhone: true,
                chapters: nil,
                position: 0,
                pubDate: pubDate,
                podcastTitle: item["podcastTitle"] as? String,
                podcastArtUri: decoded.podcastImageUrl,
                feedUrl: decoded.feedUrl
            )
            episodes.append(episode)
        }
        
        // Enforce limit and sort by pubDate descending
        self.recentEpisodes = withKnownDownloads(Array(
            episodes
                .sorted { ($0.pubDate ?? .distantPast) > ($1.pubDate ?? .distantPast) }
                .prefix(Self.recentEpisodesLimit)
        ))
        self.saveRecentEpisodes()
        logger.info("Recently updated: \(self.recentEpisodes.count) episodes")
    }
    
    private func loadLibrary() {
        if let data = UserDefaults.standard.data(forKey: "saved_library"),
           let saved = try? JSONDecoder().decode([WatchPodcast].self, from: data) {
            self.library = saved
        }
    }
    
    private func saveLibrary() {
        saveLibraryWorkItem?.cancel()
        let snapshot = library
        let workItem = DispatchWorkItem {
            if let data = try? JSONEncoder().encode(snapshot) {
                UserDefaults.standard.set(data, forKey: "saved_library")
            }
        }
        saveLibraryWorkItem = workItem
        persistenceQueue.asyncAfter(deadline: .now() + 0.5, execute: workItem)
    }
    
    /// The iPhone's file of an episode. WatchConnectivity deletes it when this method returns, so
    /// it is moved here, synchronously, to the name a Watch download of the episode uses. The first copy to land wins:
    /// one that finds the episode's file already there is left for the system to delete, and the file already there is
    /// recorded and linked as the completion. A tap on a row whose queue download is already on the Watch (library rows
    /// relink only user downloads) then still ends downloaded, as the tap's own download did before. A file nothing on
    /// the Watch wants any more is discarded instead. Runs on the WatchConnectivity queue; state changes hop to main.
    func session(_ session: WCSession, didReceive file: WCSessionFile) {
        guard let episodeId = file.metadata?["id"] as? String else {
            logger.warning("⟦phone-file⟧ received a file with no episode id: left for the system to delete")
            return
        }
        let sentOrigin = (file.metadata?["origin"] as? String).flatMap(WatchDownloadManager.DownloadOrigin.init(rawValue:))
        let filename = WatchDownloadHygiene.filename(forEpisodeId: episodeId)
        let destination = getDocumentsDirectory().appendingPathComponent(filename)
        let fileManager = FileManager.default
        // Whether the file now at `destination` is this copy: only that one may be discarded below.
        let moved: Bool
        if fileManager.fileExists(atPath: destination.path) {
            logger.info("⟦phone-file⟧ already have \(episodeId): the iPhone's copy is discarded")
            moved = false
        } else {
            do {
                try fileManager.moveItem(at: file.fileURL, to: destination)
                moved = true
            } catch {
                logger.error("⟦phone-file⟧ couldn't keep the iPhone's file of \(episodeId): error \((error as NSError).code)")
                DispatchQueue.main.async {
                    // A Watch download landed in the meantime (it records itself), or this copy can't be kept:
                    // download it here then.
                    if FileManager.default.fileExists(atPath: destination.path) {
                        self.downloadManager.endPhoneTransfer(episodeId: episodeId)
                    } else {
                        self.fallBackToWatchDownload(episodeId: episodeId, sendCancel: false)
                    }
                }
                return
            }
        }
        DispatchQueue.main.async {
            // Nothing on the Watch wants the episode now: the listener cancelled it, or deleted its download, while the
            // file was on its way. Kept, it would bring the episode back.
            guard self.wantsPhoneFile(episodeId: episodeId) else {
                self.discardUnwantedPhoneFile(episodeId: episodeId, at: destination, moved: moved)
                return
            }
            let pendingOrigin = self.downloadManager.phoneTransfers[episodeId]
                .flatMap { WatchDownloadManager.DownloadOrigin(rawValue: $0.origin) }
            self.downloadManager.completePhoneTransfer(episodeId: episodeId, filename: filename,
                                                       origin: sentOrigin ?? pendingOrigin ?? .user)
        }
    }
    
    /// Whether something on the Watch still wants the episode's file from the iPhone. Main only.
    private func wantsPhoneFile(episodeId: String) -> Bool {
        WatchPhoneTransfer.keepsArrivingFile(
            pending: downloadManager.isAwaitingPhone(episodeId: episodeId),
            asking: isAskingPhone(episodeId: episodeId),
            downloading: downloadManager.activeDownloads[episodeId] != nil,
            queued: downloadManager.isQueued(episodeId: episodeId),
            failed: downloadManager.failures[episodeId] != nil)
    }

    /// Discards a file from the iPhone that nothing wants. Only a copy the receiver itself moved into place, and
    /// only while no download recorded that name since: a file already there is a download that recorded itself. Main
    /// only.
    private func discardUnwantedPhoneFile(episodeId: String, at destination: URL, moved: Bool) {
        guard moved, !downloadManager.completedDownloads.contains(episodeId) else {
            logger.info("⟦phone-file⟧ \(episodeId): nothing wants the iPhone's file; the file already there stays")
            return
        }
        do {
            try FileManager.default.removeItem(at: destination)
            logger.info("⟦phone-file⟧ \(episodeId): nothing wants the iPhone's file; discarded")
        } catch {
            logger.error("⟦phone-file⟧ \(episodeId): couldn't discard the iPhone's unwanted file: error \((error as NSError).code)")
        }
    }

    #if os(iOS)
    func sessionDidBecomeInactive(_ session: WCSession) {}
    func sessionDidDeactivate(_ session: WCSession) {}
    #endif
}
