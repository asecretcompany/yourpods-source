import Foundation
import Observation
#if canImport(WatchConnectivity)
import WatchConnectivity
#endif
import os
import Combine

/// Protocol for WCSession to allow mocking in tests
#if canImport(WatchConnectivity)
protocol WatchSessionProtocol: AnyObject {
    var delegate: WCSessionDelegate? { get set }
    var isPaired: Bool { get }
    var isReachable: Bool { get }
    var isWatchAppInstalled: Bool { get }
    func activate()
    func updateApplicationContext(_ context: [String : Any]) throws
    func sendMessage(_ message: [String : Any], replyHandler: (([String : Any]) -> Void)?, errorHandler: ((Error) -> Void)?)
    /// Queues `userInfo` for durable delivery (`transferUserInfo`): the system delivers it later if the watch is away.
    func queueUserInfo(_ userInfo: [String: Any])
    /// Cancels every still-outstanding `queueUserInfo` transfer whose `userInfo` matches.
    func cancelQueuedUserInfo(where shouldCancel: ([String: Any]) -> Bool)
    /// Queues `file` for durable delivery (`transferFile`).
    func queueFile(_ file: URL, metadata: [String: Any])
    /// Cancels every still-outstanding `queueFile` transfer whose metadata matches.
    func cancelQueuedFiles(where shouldCancel: ([String: Any]) -> Bool)
}
#endif

#if canImport(WatchConnectivity)
extension WCSession: WatchSessionProtocol {
    func queueUserInfo(_ userInfo: [String: Any]) {
        _ = transferUserInfo(userInfo)
    }

    func cancelQueuedUserInfo(where shouldCancel: ([String: Any]) -> Bool) {
        for transfer in outstandingUserInfoTransfers where shouldCancel(transfer.userInfo) {
            transfer.cancel()
        }
    }

    func queueFile(_ file: URL, metadata: [String: Any]) {
        _ = transferFile(file, metadata: metadata)
    }

    func cancelQueuedFiles(where shouldCancel: ([String: Any]) -> Bool) {
        for transfer in outstandingFileTransfers where shouldCancel(transfer.file.metadata ?? [:]) {
            transfer.cancel()
        }
    }
}
#endif

/// Native Watch connectivity service using WCSessionDelegate.
// Concurrency-safety: mutable state is touched only on main: the @MainActor methods, the delegate hops, and
// nonisolated `sendEpisodes` (reached only from the @MainActor Task at YourPodsApp ~601). `shared` callers:
// YourPodsApp.init, the AudioManager callbacks, @MainActor EpisodeActionSyncService.onHiddenChanged.
final class WatchService: NSObject, ObservableObject, @unchecked Sendable {
    static let shared = WatchService()

    private let logger = Logger(subsystem: "com.yourpods", category: "WatchService")
    
    // Dependencies
    weak var audioManager: AudioManager?
    weak var playerManager: PlayerManager?
    weak var podcastManager: PodcastManager?
    weak var settingsManager: SettingsManager?
    
    #if canImport(WatchConnectivity)
    var session: WatchSessionProtocol = WCSession.default
    #endif
    
    // Dedup
    /// Position-blind fingerprint of the last pushed context (see `stableContextFingerprint`).
    private var lastStableFingerprint: String?
    /// Wall-clock time of the last actual `updateApplicationContext` push.
    private var lastContextPushAt: Date = .distantPast
    /// JSON of the last pushed `playback_info` block, to dedupe `updatePlaybackState()`.
    private var lastPlaybackInfoJSON: String?
    /// Bumped by every start/stop of the play/pause observation; a pending onChange from an older one is dropped.
    @MainActor private var observationGeneration: UInt = 0
    /// The engine's `isPlaying` as last seen by the observation, so only an edge pushes.
    @MainActor private var lastObservedIsPlaying: Bool?
    
    /// Merged application context
    private var currentContext: [String: Any] = [:]
    @MainActor private var queueBootstrapPublication: Task<Void, Never>?
    
    /// Reads one feed's stored login. Called off the main actor. A test seam: the default is the iPhone Keychain.
    @MainActor var feedCredentialLookup: @Sendable (String) throws -> (username: String, password: String)? = {
        try KeychainHelper.shared.readFeedCredentials(forPodcastUrl: $0)
    }
    /// The clock a credential set's version is read from. A test seam.
    @MainActor var feedCredentialClock: @Sendable () -> Date = { Date() }
    /// The set last queued for the watch, so an unchanged one isn't queued again. In memory only: never persist
    /// anything derived from a password.
    @MainActor private var lastSentFeedCredentials: [WatchWireFormat.FeedCredential]?
    /// The version the newest send took, so the next one is strictly greater. Only the send holding it may queue.
    @MainActor private var lastFeedCredentialVersion: Int64 = 0
    /// A forced send asked for since a set was last queued. A newer send that supersedes the forced one carries it.
    @MainActor private var pendingFeedCredentialForce = false
    @MainActor private var feedCredentialsObserver: NSObjectProtocol?
    /// Bumped by every start of the feed-credential input observation; a pending onChange from an older one is dropped.
    @MainActor private var feedCredentialObservationGeneration: UInt = 0

    /// The iPhone's completed download of an episode, by guid, which it sends when the watch asks for that episode's
    /// file (`WatchPhoneTransfer`). A test seam.
    @MainActor lazy var episodeFileLookup: @MainActor (String) -> URL? = { [weak self] in
        self?.podcastManager?.downloadManager?.localUrl(for: $0)
    }
    /// Episodes whose file transfer the watch cancelled. Their transfer then finishes with an error that is not a
    /// failure to report. An id leaves when that transfer finishes, or when a new transfer of the episode is queued.
    @MainActor private var cancelledEpisodeFiles: Set<String> = []

    /// Custom command handler (for queue operations from watch)
    var onCustomCommand: ((String, [String: Any]) -> Void)?
    
    private override init() {
        super.init()
        #if os(iOS)
        activateIfSupported()
        #endif
    }
    
    private func activateIfSupported() {
        #if os(iOS)
        #if canImport(WatchConnectivity)
        guard WCSession.isSupported() else {
            logger.info("WatchConnectivity not supported on this device")
            return
        }
        session.delegate = self
        session.activate()
        logger.info("WCSession activated")
        #endif
        #endif
    }
    
    // MARK: - Queue Sync

    /// Assemble the watch queue payload (currentItem + upcoming, capped at 50).
    @MainActor
    func buildQueuePayload(watchSyncCount: Int = 5) -> [[String: Any]] {
        let upcomingQueue = audioManager?.queue ?? []
        let currentItem = audioManager?.currentItem

        var fullQueue: [QueueItem] = []
        // A segment is not an episode the watch can play or download: it is a bounded
        // range of another episode's audio.
        if let currentItem, !currentItem.isPlaylistSegment { fullQueue.append(currentItem) }
        // A clip row is not an episode either: its id is the clip's, so the watch could neither play nor download it.
        let episodeRows = upcomingQueue.filter { !$0.isClipRow }
        if episodeRows.count != upcomingQueue.count {
            logger.debug("⟦CLIPROW⟧ watch payload leaves out \(upcomingQueue.count - episodeRows.count) clip row(s)")
        }
        fullQueue.append(contentsOf: episodeRows)

        let metadataLimit = min(fullQueue.count, 50)
        return (0..<metadataLimit).map { i in
            Self.queueItemPayload(fullQueue[i], autoDownload: i < watchSyncCount)
        }
    }

    /// One watch queue row. Falls back to the podcast logo because queue rows
    /// rebuilt from the server often carry no episode artwork — only the logo
    /// merged into `fallbackArtworkUrl`. The logo also rides along as a second
    /// choice, but only when it differs from `artUri`: the context holds up to
    /// 50 rows, and one that grows too large isn't delivered at all.
    ///
    /// The chain is the iPhone's own Now Playing chain
    /// (`AudioManager.artworkCandidates`), so both screens agree on an
    /// episode's artwork. `""` — a server row can carry `artUrl: ""` — is not
    /// artwork, and must not beat the logo (an old watch shows `""` as blank).
    ///
    /// `url` is the enclosure with tracking prefixes stripped when the item is private-mode (P3), and `podcastUrl`
    /// is the feed, so the watch can find that feed's login. Both are additive: an older watch ignores `podcastUrl`
    /// and plays the stripped URL like any other.
    static func queueItemPayload(_ item: QueueItem, autoDownload: Bool) -> [String: Any] {
        let candidates = AudioManager.artworkCandidates(for: item).compactMap { WatchWireFormat.nonEmpty($0) }
        return WatchWireFormat.encodeQueueItem(.init(
            id: item.id,
            title: item.title,
            album: item.podcastTitle,
            artist: item.podcastTitle,
            duration: item.durationSeconds ?? 0,
            position: item.positionSeconds,
            url: WatchWireFormat.playableURL(item.audioUrl, privacyMode: item.privacyMode),
            artUri: candidates.first,
            autoDownload: autoDownload,
            isAvailableOnPhone: true,
            chapters: nil,
            podcastArtUri: candidates.dropFirst().first,
            podcastUrl: item.podcastUrl))
    }

    /// One row of the watch's episode lists (`episodes_for_feed`,
    /// `recent_episodes`). Most feeds have no per-episode image, so the
    /// podcast logo is the artwork — same chain as `EpisodeRow`.
    ///
    /// `podcast`: the row's podcast when the caller already holds it. Both
    /// producers do, and reading `episode.podcast` instead is a SwiftData
    /// inverse-relationship fault per row on the main actor — for a feed
    /// message that is every episode of the feed.
    ///
    /// `includingPodcastArt: false` for `episodes_for_feed`: it sends a whole
    /// feed in one uncapped `sendMessage`, and the watch already holds that
    /// podcast's logo from its library entry, so the row carries neither the
    /// logo fallback nor `podcastArtUri`. A ~100-byte URL on every row of a
    /// 1,000-episode feed is what pushes the message past WatchConnectivity's
    /// size limit, and an oversized message is not delivered at all. For the same
    /// reason it carries no `feedUrl`: the watch stamps the feed it asked for.
    ///
    /// `privacyMode`: the podcast's resolved P3 setting (`effectivePrivacyMode`). When true the enclosure goes out with
    /// tracking prefixes stripped, which is the URL the phone itself would play.
    static func episodeListItem(for episode: Episode,
                                podcast: Podcast? = nil,
                                includingPodcastArt: Bool = true,
                                privacyMode: Bool = false) -> WatchWireFormat.EpisodeListItem {
        // Resolved once, and only for a row that sends it: a lean feed row never faults `episode.podcast`.
        let owner = includingPodcastArt ? (podcast ?? episode.podcast) : nil
        let logoUrl = owner?.logoUrl
        return .init(
            guid: episode.guid,
            title: episode.title,
            duration: episode.durationSeconds ?? 0,
            audioUrl: WatchWireFormat.playableURL(episode.audioUrl, privacyMode: privacyMode),
            imageUrl: episode.imageUrl ?? logoUrl,
            podcastImageUrl: logoUrl,
            feedUrl: owner?.url)
    }

    /// Whether P3 applies to `podcast`'s episodes: its own setting, else the global one (`p3Default`). The order
    /// `DownloadRequest.make` uses, minus the Episode sheet's override. An unknown podcast follows the global setting.
    static func effectivePrivacyMode(for podcast: Podcast?, p3Default: Bool) -> Bool {
        podcast?.effectiveSettings.privacyMode ?? p3Default
    }

    /// A feed's `episodes_for_feed` rows: its newest `feedEpisodeLimit` episodes, newest first, and fewer when their rows
    /// don't fit one message. The whole feed went in one message, so a 1,000-episode feed never reached the watch.
    /// `privacyMode` is the feed's resolved P3 setting (`effectivePrivacyMode`): every caller decides it.
    static func episodesForFeedPayload(_ episodes: [Episode], privacyMode: Bool) -> [[String: Any]] {
        let rows = episodes.sorted { ($0.pubDate ?? .distantPast) > ($1.pubDate ?? .distantPast) }
            .prefix(feedEpisodeLimit)
            .map {
                WatchWireFormat.encodeEpisodeListItem(
                    episodeListItem(for: $0, includingPodcastArt: false, privacyMode: privacyMode))
            }
        return Array(rows.prefix(largestFitting(upTo: rows.count) { fitsOneMessage(Array(rows.prefix($0))) }))
    }

    /// Reply payload for the watch's refresh_queue round-trip.
    @MainActor
    func refreshQueueReply() async -> [String: Any] {
        // Sync to Apple Watch off: no queue, so the watch's background refresh has nothing to auto-download
        // The watch reads only `queue` from this reply and tolerates its absence.
        guard settingsManager?.watchSyncEnabled ?? true else {
            logger.debug("refresh_queue answered disabled (watch sync off)")
            return ["status": "disabled"]
        }
        if let audioManager {
            do { try await audioManager.awaitQueueRestoration() }
            catch { return ["status": "unavailable"] }
            guard self.audioManager === audioManager else { return ["status": "unavailable"] }
        }
        let limit = settingsManager?.watchSyncPodcastLimit ?? 5
        return ["status": "ok", "queue": buildQueuePayload(watchSyncCount: limit)]
    }

    /// Sync using the user's actual settings. All internal triggers
    /// (activation, refresh_queue) must use this, never bare syncQueue().
    @MainActor
    func syncQueueWithSettings() {
        syncQueue(
            autoSyncEnabled: settingsManager?.watchSyncEnabled ?? true,
            watchSyncCount: settingsManager?.watchSyncPodcastLimit ?? 5,
            watchPositionSyncInterval: settingsManager?.watchPositionSyncInterval ?? 30
        )
    }

    /// The Watch context's skip keys. `skipForwardSeconds` /
    /// `skipBackwardSeconds` stay the GLOBAL: standalone Watch playback uses them, and installed Watch builds read them with
    /// that meaning. `phoneSkip…` carry the phone's loaded show's distances, for the Watch's remote player only, whose skips
    /// run on the phone (`skipForward` / `skipBackward` commands) and so move by those.
    static func skipContext(loaded: SkipIntervals, global: SkipIntervals) -> [String: Int] {
        ["skipForwardSeconds": global.forward, "skipBackwardSeconds": global.backward,
         "phoneSkipForwardSeconds": loaded.forward, "phoneSkipBackwardSeconds": loaded.backward]
    }

    /// Sync the playback queue to the watch via application context.
    @MainActor
    func syncQueue(autoSyncEnabled: Bool = true, watchSyncCount: Int = 5, watchPositionSyncInterval: Int = 30) {
        if let audioManager {
            guard !audioManager.queuePersistenceReadOnly else { return }
            if audioManager.queueRestorationState != .ready {
                guard audioManager.queueRestorationState == .loading, queueBootstrapPublication == nil else { return }
                queueBootstrapPublication = Task { @MainActor [weak self, weak audioManager] in
                    guard let self, let audioManager else { return }
                    defer { self.queueBootstrapPublication = nil }
                    do { try await audioManager.awaitQueueRestoration() } catch { return }
                    guard self.audioManager === audioManager else { return }
                    self.syncQueue(autoSyncEnabled: autoSyncEnabled, watchSyncCount: watchSyncCount,
                                   watchPositionSyncInterval: watchPositionSyncInterval)
                }
                return
            }
        }
        #if os(iOS)
        #if canImport(WatchConnectivity)
        guard autoSyncEnabled else {
            logger.debug("Sync skipped (watch sync disabled in settings)")
            return
        }
        // applicationContext doesn't require isReachable — it's delivered
        // when the watch app next launches, even if the screen is off.
        guard session.isPaired else {
            logger.debug("syncQueue dropped — watch not paired")
            return
        }
        
        let contextQueue = buildQueuePayload(watchSyncCount: watchSyncCount)

        currentContext["queue"] = contextQueue
        currentContext["speed"] = audioManager?.playbackRate ?? 1.0
        currentContext["positionSyncInterval"] = watchPositionSyncInterval
        
        // Push Watch download network policy from user setting
        currentContext["wifiOnly"] = settingsManager?.watchDownloadWiFiOnly ?? true

        // Skip-interval parity — stable metadata (not per-tick position), so it
        // MUST participate in the fingerprint below: adding/changing these should
        // trigger a push, unlike the position fields the fingerprint strips.
        let globalSkip = SkipIntervals(forward: settingsManager?.skipForwardSeconds ?? SkipIntervals.fallback.forward,
                                       backward: settingsManager?.skipBackwardSeconds ?? SkipIntervals.fallback.backward)
        for (key, seconds) in Self.skipContext(loaded: audioManager?.skipIntervals ?? globalSkip, global: globalSkip) {
            currentContext[key] = seconds
        }

        // Fingerprint that IGNORES per-item positions: position ticks every ~5s
        // during playback and previously forced a full context push each time.
        let stableFingerprint = Self.stableContextFingerprint(of: currentContext)
        let positionInterval = TimeInterval(watchPositionSyncInterval)
        let positionOnlyChange = (stableFingerprint == lastStableFingerprint)

        if positionOnlyChange, Date().timeIntervalSince(lastContextPushAt) < positionInterval {
            logger.debug("Skipping context push (position-only change within \(Int(positionInterval))s)")
            return
        }

        do {
            try session.updateApplicationContext(currentContext)
            lastStableFingerprint = stableFingerprint
            lastContextPushAt = Date()
            logger.info("Application context updated (\(contextQueue.count) items including current)")
        } catch {
            if error.localizedDescription.contains("not installed") {
                logger.debug("Sync skipped (Watch app not installed)")
            } else {
                logger.error("Sync failed: \(error.localizedDescription)")
            }
        }
        #endif
        #endif
    }

    /// Deterministic serialization of the context with volatile position
    /// fields zeroed, so position ticks don't count as changes.
    private static func stableContextFingerprint(of context: [String: Any]) -> String {
        var stripped = context
        if let queue = context["queue"] as? [[String: Any]] {
            stripped["queue"] = queue.map { item -> [String: Any] in
                var copy = item
                copy["position"] = 0
                return copy
            }
        }
        guard JSONSerialization.isValidJSONObject(stripped),
              let data = try? JSONSerialization.data(withJSONObject: stripped, options: [.sortedKeys]) else {
            return UUID().uuidString  // un-serializable → treat as changed
        }
        return String(decoding: data, as: UTF8.self)
    }

    // MARK: - Playback State Sync
    
    @MainActor
    func updatePlaybackState() {
        #if os(iOS)
        #if canImport(WatchConnectivity)
        guard session.isPaired else {
            logger.debug("updatePlaybackState dropped — watch not paired")
            return
        }

        let info: [String: Any] = [
            "title": audioManager?.currentItem?.title ?? "Not Playing",
            "artist": audioManager?.currentItem?.podcastTitle ?? "",
            "isPlaying": audioManager?.isPlaying ?? false,
            "episodeId": audioManager?.currentItem?.id ?? "",
        ]
        // playback_info is tiny but updateApplicationContext resends the WHOLE
        // merged context (queue included) — only push when it actually changed.
        guard let data = try? JSONSerialization.data(withJSONObject: info, options: [.sortedKeys]) else {
            logger.error("Failed to serialize playback info; skipping push")
            return
        }
        let json = String(decoding: data, as: UTF8.self)
        guard json != lastPlaybackInfoJSON else {
            logger.debug("Skipping playback state push (unchanged)")
            return
        }
        lastPlaybackInfoJSON = json

        currentContext["playback_info"] = info
        do {
            try session.updateApplicationContext(currentContext)
        } catch {
            if !error.localizedDescription.contains("not installed") {
                logger.error("Failed to update playback state: \(error.localizedDescription)")
            }
        }
        #endif
        #endif
    }

    /// Push `playback_info` on every play/pause edge of the phone's engine, not only on an item change.
    /// A lock-screen, AirPods, CarPlay or in-app pause changes no item, so without this the watch kept showing
    /// "playing". Observes only `isPlaying`, which the periodic time observer never writes, and pushes only on an edge.
    @MainActor
    func startObservingPlaybackState() {
        observationGeneration &+= 1
        lastObservedIsPlaying = audioManager?.isPlaying
        observePlaybackState(generation: observationGeneration)
    }

    /// Ends the observation started by `startObservingPlaybackState()`: a pending change is dropped.
    @MainActor
    func stopObservingPlaybackState() {
        observationGeneration &+= 1
    }

    @MainActor
    private func observePlaybackState(generation: UInt) {
        guard generation == observationGeneration, let audioManager else { return }
        _ = withObservationTracking { audioManager.isPlaying } onChange: { [weak self] in
            Task { @MainActor [weak self] in self?.playbackStateDidChange(generation: generation) }
        }
    }

    @MainActor
    private func playbackStateDidChange(generation: UInt) {
        guard generation == observationGeneration else { return }
        observePlaybackState(generation: generation)
        let isPlaying = audioManager?.isPlaying
        guard isPlaying != lastObservedIsPlaying else { return }
        lastObservedIsPlaying = isPlaying
        updatePlaybackState()
    }

    // MARK: - Library Sync
    
    /// The subscription list in watch wire format, fitted to one message, or `nil` while there is no library to read.
    @MainActor
    private func libraryPayload() -> [[String: Any]]? {
        guard let subscriptions = podcastManager?.subscriptions else { return nil }
        let p3Default = settingsManager?.p3Enabled ?? false
        let groups = settingsManager?.activeProfileId.map { PodcastGroup.loadGroups(forProfileId: $0) } ?? []
        let groupsById = Dictionary(groups.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        let rows = Self.fittedLibrary(subscriptions.map { podcast in
            let folder = podcast.groupId.flatMap { groupsById[$0] }
            return WatchWireFormat.LibraryItem(feedUrl: podcast.url, title: podcast.title,
                                        artUri: podcast.logoUrl, author: podcast.author ?? "",
                                        privacyMode: Self.effectivePrivacyMode(for: podcast, p3Default: p3Default),
                                        folderId: folder?.id, folderName: folder?.name, folderOrder: folder?.sortOrder)
        })
        if rows.count < subscriptions.count {
            logger.warning("Library for the watch: \(rows.count) of \(subscriptions.count) shows fit one message")
        }
        return rows
    }

    // MARK: - Message size

    /// The most a library reply or a feed's `episodes_for_feed` may encode to. WatchConnectivity refuses a message or a
    /// reply over about 64 KB and the watch then hears nothing, so Watch Library failed on every retry above ~200 shows.
    /// Measured as the binary property list the session sends, with room left for the envelope.
    static let messageBudget = 60_000

    /// The newest episodes a feed's `episodes_for_feed` carries.
    static let feedEpisodeLimit = 100

    private static func fitsOneMessage(_ rows: [[String: Any]]) -> Bool {
        guard let data = try? PropertyListSerialization.data(fromPropertyList: rows, format: .binary, options: 0) else {
            return false
        }
        return data.count <= messageBudget
    }

    /// The largest `n` in `0...upper` for which `fits(n)` holds, when it holds up to some `n` and not after it.
    private static func largestFitting(upTo upper: Int, _ fits: (Int) -> Bool) -> Int {
        if fits(upper) { return upper }
        var low = 0, high = upper - 1
        while low < high {
            let mid = (low + high + 1) / 2
            if fits(mid) { low = mid } else { high = mid - 1 }
        }
        return low
    }

    /// Library rows that fit one message: every show with its artwork when they fit. Otherwise the artwork goes from the
    /// end of the library first, and only a library too big with no artwork at all loses shows, from the end.
    static func fittedLibrary(_ items: [WatchWireFormat.LibraryItem]) -> [[String: Any]] {
        func rows(count: Int, withArtwork artworkCount: Int) -> [[String: Any]] {
            items.prefix(count).enumerated().map { index, item in
                WatchWireFormat.encodeLibraryItem(index < artworkCount ? item : WatchWireFormat.LibraryItem(
                    feedUrl: item.feedUrl, title: item.title, artUri: nil, author: item.author,
                    privacyMode: item.privacyMode, folderId: item.folderId,
                    folderName: item.folderName, folderOrder: item.folderOrder))
            }
        }
        let artwork = largestFitting(upTo: items.count) { fitsOneMessage(rows(count: items.count, withArtwork: $0)) }
        let everyShow = rows(count: items.count, withArtwork: artwork)
        if artwork > 0 || fitsOneMessage(everyShow) { return everyShow }
        // Preserve the complete library before optional folder metadata when the latter exceeds the budget.
        let flatItems = items.map { item in
            WatchWireFormat.LibraryItem(feedUrl: item.feedUrl, title: item.title, artUri: item.artUri,
                                        author: item.author, privacyMode: item.privacyMode)
        }
        if flatItems != items { return fittedLibrary(flatItems) }
        return rows(count: largestFitting(upTo: items.count) { fitsOneMessage(rows(count: $0, withArtwork: 0)) },
                    withArtwork: 0)
    }

    /// Reply payload for the watch's request_library round-trip.
    ///
    /// A `library` key means the phone answered, and an empty list is a real answer: the watch
    /// clears its copy. Without a library to read the key is left out, so the watch keeps what it has.
    /// No reachability check: a reply to a message already in flight is always sent.
    @MainActor
    func libraryReply() -> [String: Any] {
        guard let library = libraryPayload() else {
            logger.warning("request_library: no library to read yet, replying unavailable")
            return ["status": "unavailable"]
        }
        logger.info("Library reply: \(library.count) podcasts")
        return ["status": "ok", "library": library]
    }

    /// Push the library as its own message. Only a watch build that sends `request_library`
    /// without a reply handler still lands here; newer ones are answered by `libraryReply()`.
    @MainActor
    func syncLibrary() {
        #if os(iOS)
        #if canImport(WatchConnectivity)
        guard session.isPaired, session.isReachable else {
            logger.debug("syncLibrary dropped — watch unreachable (isPaired: \(self.session.isPaired), isReachable: \(self.session.isReachable))")
            return
        }
        guard let libraryData = libraryPayload() else {
            logger.debug("syncLibrary dropped — no library to read yet")
            return
        }

        session.sendMessage(["library": libraryData], replyHandler: nil) { @Sendable error in
            if error.localizedDescription.contains("not installed") {
                self.logger.debug("Library sync skipped (Watch app not installed)")
            } else {
                self.logger.error("Library sync failed: \(error.localizedDescription)")
            }
        }
        logger.info("Library synced: \(libraryData.count) podcasts")
        
        // Proactively send recently updated episodes alongside library
        sendRecentEpisodes()
        #endif
        #endif
    }
    
    // MARK: - Send Episodes
    
    func sendEpisodes(feedUrl: String, episodes: [[String: Any]]) {
        #if os(iOS)
        #if canImport(WatchConnectivity)
        guard session.isPaired, session.isReachable else {
            // Firing guard — the watch's request_episodes and this reply can
            // race an asymmetric reachability window (reachable when the watch
            // asked, unreachable by the time iOS replies), silently dropping
            // episodes the watch is still waiting on. Not redesigned here: the
            // watch already recovers via its own request timeout → failed state
            // → retry.
            logger.debug("sendEpisodes(\(feedUrl)) dropped — watch unreachable (isPaired: \(self.session.isPaired), isReachable: \(self.session.isReachable))")
            return
        }

        session.sendMessage([
            "episodes_for_feed": [
                "feedUrl": feedUrl,
                "episodes": episodes,
            ]
        ], replyHandler: nil) { @Sendable error in
            self.logger.error("Failed to send episodes to watch: \(error.localizedDescription)")
        }
        logger.info("Sent \(episodes.count) episodes for \(feedUrl) to watch")
        #endif
        #endif
    }
    
    // MARK: - Recently Updated Episodes
    
    @MainActor private var recentEpisodeObservationGeneration: UInt = 0

    @MainActor
    func startObservingRecentEpisodeInputs() {
        recentEpisodeObservationGeneration &+= 1
        observeRecentEpisodeInputs(generation: recentEpisodeObservationGeneration)
    }

    @MainActor
    private func observeRecentEpisodeInputs(generation: UInt) {
        withObservationTracking {
            _ = settingsManager?.recentEpisodePreferences
            _ = settingsManager?.activeProfileId
            _ = podcastManager?.subscriptions
            _ = podcastManager?.libraryReloadCount
        } onChange: { [weak self] in
            Task { @MainActor [weak self] in
                guard let self, generation == self.recentEpisodeObservationGeneration else { return }
                self.observeRecentEpisodeInputs(generation: generation)
                self.sendRecentEpisodes()
            }
        }
    }

    /// Send Recently Updated using the phone's choices and the watch's ten-row capacity.
    @MainActor
    func sendRecentEpisodes() {
        #if os(iOS)
        #if canImport(WatchConnectivity)
        guard session.isPaired, session.isReachable else {
            // Same asymmetric-reachability drop as sendEpisodes — log so a
            // silently-dropped "Recently Updated" push is diagnosable.
            logger.debug("sendRecentEpisodes dropped — watch unreachable (isPaired: \(self.session.isPaired), isReachable: \(self.session.isReachable))")
            return
        }
        guard let podcastManager else { return }
        
        let dateFormatter = ISO8601DateFormatter()
        
        // Filter episodes using the shared 3-month recency cutoff, over one bounded fetch (audit 08.8)
        let filtered = RecentlyUpdatedFilter.filter(
            episodes: podcastManager.recentlyUpdatedCandidates(),
            preferences: settingsManager?.recentEpisodePreferences ?? .init(),
            surface: .watch,
            isHidden: { [weak podcastManager] episode in
                podcastManager?.episodeActionSync.isHidden(guid: episode.guid) ?? false
            }
        ).episodes
        
        let p3Default = settingsManager?.p3Enabled ?? false
        let recentEpisodes: [[String: Any]] = filtered.map { episode in
            let podcast = episode.podcast
            var dict = WatchWireFormat.encodeEpisodeListItem(Self.episodeListItem(
                for: episode, podcast: podcast,
                privacyMode: Self.effectivePrivacyMode(for: podcast, p3Default: p3Default)))
            dict["podcastTitle"] = podcast?.title ?? ""
            dict["pubDate"] = episode.pubDate.map { dateFormatter.string(from: $0) } ?? ""
            return dict
        }
        
        session.sendMessage(["recent_episodes": recentEpisodes], replyHandler: nil) { @Sendable error in
            self.logger.error("Failed to send recent episodes to watch: \(error.localizedDescription)")
        }
        logger.info("Sent \(recentEpisodes.count) recent episodes to watch")
        #endif
        #endif
    }
}

// MARK: - Feed credentials

#if os(iOS)
#if canImport(WatchConnectivity)
extension WatchService {
    /// `count` stored logins couldn't be read (the Keychain is locked before first unlock, say), so the set isn't known.
    struct FeedCredentialsUnreadable: Error, Equatable {
        let count: Int
    }

    /// The logins the watch holds: one per subscribed feed that requires a login and has one stored,
    /// deduped and sorted by feed URL, so the same library always gives the same set. Empty when Sync to Apple Watch is
    /// off, which wipes the watch. `lookup` reads the Keychain: run this off the main actor. It answers nil for no
    /// stored login and throws when the login can't be read.
    ///
    /// - Throws: `FeedCredentialsUnreadable` when any lookup throws. A partial set would delete the unreadable logins
    ///   from the watch, as an empty one would.
    static func feedCredentialItems(feeds: [(url: String, requiresAuth: Bool)], syncEnabled: Bool,
                                    lookup: (String) throws -> (username: String, password: String)?) throws
        -> [WatchWireFormat.FeedCredential] {
        guard syncEnabled else { return [] }
        var unreadable = 0
        let urls = Set(feeds.filter { $0.requiresAuth }.map { $0.url }).sorted()
        let items = urls.compactMap { url -> WatchWireFormat.FeedCredential? in
            do {
                return try lookup(url).map {
                    WatchWireFormat.FeedCredential(feedUrl: url, username: $0.username, password: $0.password)
                }
            } catch {
                unreadable += 1
                return nil
            }
        }
        if unreadable > 0 { throw FeedCredentialsUnreadable(count: unreadable) }
        return items
    }

    /// The version a new credential set takes: above every version this iPhone gave before, in this
    /// process (`lastTaken`) or an earlier one (`persisted`), and otherwise the clock in milliseconds. The watch applies
    /// only a strictly newer set, so a clock set back across a relaunch must not make every later set, the Sync to Apple
    /// Watch off wipe included, look older than the last one.
    static func nextFeedCredentialVersion(now: Date, lastTaken: Int64, persisted: Int64) -> Int64 {
        max(Int64(now.timeIntervalSince1970 * 1000), max(lastTaken, persisted) + 1)
    }

    /// Queues the credential set for the watch over `transferUserInfo`, which the system delivers later if the watch is
    /// away, never over the persisted application context. A still-outstanding older set is cancelled first, so a stale
    /// login never lands after a newer one.
    ///
    /// - Parameter force: queue the set even when it's the one last sent. Activation and `request_library` force it,
    ///   because they re-deliver to a reinstalled or newly paired watch.
    @MainActor
    func sendFeedCredentials(force: Bool) async {
        // Kept until a set is queued: a send that returns early, or is superseded, doesn't lose the force.
        pendingFeedCredentialForce = pendingFeedCredentialForce || force
        // Without settings Sync to Apple Watch isn't known: send nothing rather than guess on.
        guard let settings = settingsManager else {
            logger.debug("Feed logins not sent: no settings to read yet")
            return
        }
        let syncEnabled = settings.watchSyncEnabled
        let feeds: [(url: String, requiresAuth: Bool)]
        if syncEnabled {
            // With no library to read the set isn't known, and an empty one would wipe the watch (as `libraryReply()`
            // leaves the library out).
            guard let subscriptions = podcastManager?.subscriptions else {
                logger.debug("Feed logins not sent: no library to read yet")
                return
            }
            feeds = subscriptions.map { ($0.url, $0.requiresAuth) }
        } else {
            feeds = []
        }
        // Taken before the Keychain read suspends: a send that read earlier carries the older version. Above the last one
        // this device persisted too, so a relaunch with the clock set back still sends a set the watch accepts.
        let version = Self.nextFeedCredentialVersion(now: feedCredentialClock(), lastTaken: lastFeedCredentialVersion,
                                                     persisted: settings.watchFeedCredentialVersion)
        lastFeedCredentialVersion = version
        settings.watchFeedCredentialVersion = version
        let lookup = feedCredentialLookup
        let items: [WatchWireFormat.FeedCredential]
        do {
            items = try await Task.detached(priority: .utility) {
                try Self.feedCredentialItems(feeds: feeds, syncEnabled: syncEnabled, lookup: lookup)
            }.value
        } catch {
            // Not known is not empty: queue nothing and record nothing, so the next trigger retries.
            let unreadable = (error as? FeedCredentialsUnreadable)?.count ?? 0
            logger.warning("Feed credential send skipped: \(unreadable) logins unreadable")
            return
        }

        // The newest send started decides: it read after this one, and it may have seen Sync to Apple Watch off.
        guard version == lastFeedCredentialVersion else {
            logger.debug("Feed logins v\(version) dropped: a newer send started")
            return
        }
        // Belt and braces: sync switched off while this read ran, before any newer send started.
        guard items.isEmpty || settingsManager?.watchSyncEnabled == true else {
            logger.debug("Feed logins dropped (\(items.count) items): Sync to Apple Watch is off now")
            return
        }
        // `pendingFeedCredentialForce` already holds this send's `force`, and any superseded send's.
        guard pendingFeedCredentialForce || items != lastSentFeedCredentials else {
            logger.debug("Feed logins unchanged (\(items.count) items); not queued again")
            return
        }
        guard session.isPaired, session.isWatchAppInstalled else {
            logger.debug("Feed logins not queued (isPaired: \(self.session.isPaired), isWatchAppInstalled: \(self.session.isWatchAppInstalled))")
            return
        }
        session.cancelQueuedUserInfo { $0[WatchWireFormat.feedCredentialsKey] != nil }
        session.queueUserInfo(WatchWireFormat.encodeFeedCredentials(.init(version: version, items: items)))
        lastSentFeedCredentials = items
        pendingFeedCredentialForce = false
        logger.info("Feed logins queued for the watch: \(items.count) items, version \(version)")
    }

    /// Sends the credential set whenever a login is saved or deleted, the subscribed feeds or their `requiresAuth`
    /// change, or Sync to Apple Watch is switched. Calling it again replaces the earlier observation.
    @MainActor
    func startObservingFeedCredentialInputs() {
        if let feedCredentialsObserver { NotificationCenter.default.removeObserver(feedCredentialsObserver) }
        // The notification's object is the feed URL; it is never read here, so it can't reach a log.
        feedCredentialsObserver = NotificationCenter.default.addObserver(
            forName: KeychainHelper.feedCredentialsDidChange, object: nil, queue: .main
        ) { @Sendable [weak self] _ in
            Task { @MainActor [weak self] in await self?.sendFeedCredentials(force: false) }
        }
        feedCredentialObservationGeneration &+= 1
        observeFeedCredentialInputs(generation: feedCredentialObservationGeneration)
    }

    @MainActor
    private func observeFeedCredentialInputs(generation: UInt) {
        guard generation == feedCredentialObservationGeneration else { return }
        _ = withObservationTracking {
            (podcastManager?.subscriptions.map { ($0.url, $0.requiresAuth) }, settingsManager?.watchSyncEnabled)
        } onChange: { [weak self] in
            Task { @MainActor [weak self] in self?.feedCredentialInputsDidChange(generation: generation) }
        }
    }

    @MainActor
    private func feedCredentialInputsDidChange(generation: UInt) {
        guard generation == feedCredentialObservationGeneration else { return }
        observeFeedCredentialInputs(generation: generation)
        Task { await sendFeedCredentials(force: false) }
    }
}
#endif
#endif

// MARK: - WCSessionDelegate

#if os(iOS)
#if canImport(WatchConnectivity)
extension WatchService: WCSessionDelegate {
    func session(_ session: WCSession, activationDidCompleteWith activationState: WCSessionActivationState, error: Error?) {
        if let error {
            logger.error("WCSession activation failed: \(error.localizedDescription)")
        } else {
            logger.info("WCSession activated: \(activationState.rawValue)")
            // Perform initial queue sync on activation
            DispatchQueue.main.async {
                self.syncQueueWithSettings()
                self.updatePlaybackState()
                // Forced: a reinstalled or newly paired watch has none of the logins this process already sent.
                Task { await self.sendFeedCredentials(force: true) }
            }
        }
    }
    
    func sessionDidBecomeInactive(_ session: WCSession) {
        logger.info("WCSession became inactive")
    }
    
    func sessionDidDeactivate(_ session: WCSession) {
        logger.info("WCSession deactivated — reactivating")
        session.activate()
    }
    
    func session(_ session: WCSession, didReceiveMessage message: [String: Any]) {
        handleMessage(message)
    }
    
    func session(_ session: WCSession, didReceiveMessage message: [String: Any], replyHandler: @escaping ([String: Any]) -> Void) {
        let name = message["command"] as? String
        if name == "refresh_queue" || name == "request_library" || name == WatchPhoneTransfer.requestCommand {
            // Read the payload here; only the Sendable command crosses into the main-actor Task.
            let command = WatchCommand(message)
            // Concurrency-safety: WCSession's replyHandler may be called from any thread
            // (it only enqueues the reply); it is called exactly once, inside the Task below.
            nonisolated(unsafe) let replyHandler = replyHandler
            Task { @MainActor [weak self] in
                guard let self else {
                    // self is gone, so the instance logger is unreachable — log inline.
                    Logger(subsystem: "com.yourpods", category: "WatchService")
                        .warning("WatchService deallocated during \(name ?? "", privacy: .public) reply; sending gone")
                    replyHandler(["status": "gone"])
                    return
                }
                if name == "request_library" {
                    // The reply is the delivery, so the library is not also pushed as a message.
                    // The request has always refreshed Recently Updated too; that still goes out.
                    replyHandler(self.libraryReply())
                    self.sendRecentEpisodes()
                    // A watch asking for its library may be newly installed: it gets the logins again (forced).
                    await self.sendFeedCredentials(force: true)
                } else if name == WatchPhoneTransfer.requestCommand {
                    replyHandler(self.episodeFileReply(episodeId: command?.episodeId, origin: command?.origin))
                } else {
                    replyHandler(await self.refreshQueueReply())
                    if let command { self.handle(command) }  // still refresh the durable applicationContext
                }
            }
        } else {
            handleMessage(message)
            replyHandler(["status": "ok"])
        }
    }

    /// Durable delivery path: progress sent via `transferUserInfo` arrives here even when the app was
    /// backgrounded/unreachable when the watch sent it. Routes through the same handler as live messages.
    func session(_ session: WCSession, didReceiveUserInfo userInfo: [String: Any] = [:]) {
        handleMessage(userInfo)
    }
    
    private func handleMessage(_ message: [String: Any]) {
        guard let command = WatchCommand(message) else { return }
        handle(command)
    }

    // MARK: - The iPhone's file first

    /// Answers the watch's `request_episode_file`: queues this iPhone's downloaded copy of the episode and says
    /// `transferring`, or says why not, so the watch downloads it itself. The transfer carries the audio and its
    /// metadata (`id`, `origin`) only.
    @MainActor
    private func episodeFileReply(episodeId: String?, origin: String?) -> [String: Any] {
        guard let episodeId else {
            logger.warning("request_episode_file without an episode id: replying unavailable")
            return ["status": "unavailable"]
        }
        // Not known yet is not on: the watch downloads it itself (as for the logins).
        let syncEnabled = settingsManager?.watchSyncEnabled ?? false
        let fileURL = syncEnabled ? episodeFileLookup(episodeId) : nil
        let reply = WatchPhoneTransfer.reply(syncEnabled: syncEnabled, fileURL: fileURL)
        if let fileURL, WatchPhoneTransfer.decision(forReply: reply) == .awaitPhone {
            // A new transfer: a cancel recorded for an earlier one must not hide this one's failure.
            cancelledEpisodeFiles.remove(episodeId)
            session.queueFile(fileURL, metadata: ["id": episodeId, "origin": origin ?? "user"])
        }
        logger.info("request_episode_file \(episodeId): \(reply["status"] as? String ?? "", privacy: .public)")
        return reply
    }

    func session(_ session: WCSession, didFinish fileTransfer: WCSessionFileTransfer, error: Error?) {
        // Read the Sendable pieces here; only they cross to main.
        let episodeId = fileTransfer.file.metadata?["id"] as? String
        let failed = error != nil
        if let error {
            logger.notice("A file transfer to the watch ended with error \((error as NSError).code)")
        }
        DispatchQueue.main.async { [weak self] in
            self?.episodeFileTransferDidFinish(episodeId: episodeId, failed: failed)
        }
    }

    /// A file transfer to the watch finished. A failed one tells the watch durably, so it downloads the episode itself,
    /// unless the watch cancelled it (it already chose).
    @MainActor
    func episodeFileTransferDidFinish(episodeId: String?, failed: Bool) {
        guard let episodeId else {
            logger.debug("A file transfer with no episode id finished (failed: \(failed))")
            return
        }
        let cancelled = cancelledEpisodeFiles.remove(episodeId) != nil
        guard failed else {
            logger.info("Episode file \(episodeId) delivered to the watch")
            return
        }
        guard !cancelled else {
            logger.info("Episode file \(episodeId) cancelled by the watch: no failure to report")
            return
        }
        session.queueUserInfo(["command": WatchPhoneTransfer.failedCommand, "episodeId": episodeId])
        logger.info("Episode file \(episodeId) failed: the watch will download it itself")
    }

    /// A watch command with every payload field this service reads, taken from the message on the
    /// WCSession delegate thread so that only Sendable values cross to the main queue.
    private struct WatchCommand: Sendable {
        let name: String
        let episodeId: String?
        let sentAt: TimeInterval?
        let position: Int?
        let podcastName: String?
        let feedUrl: String?
        /// Who asked for an episode's file (`request_episode_file`): `"user"` or `"queue"`.
        let origin: String?

        init?(_ message: [String: Any]) {
            guard let name = message["command"] as? String else { return nil }
            self.name = name
            episodeId = message["episodeId"] as? String
            sentAt = message["sentAt"] as? TimeInterval
            position = message["position"] as? Int
            podcastName = message["podcastName"] as? String
            feedUrl = message["feedUrl"] as? String
            origin = message["origin"] as? String
        }
    }

    private func handle(_ command: WatchCommand) {
        logger.info("Received command from watch: \(command.name)")
        
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            
            switch command.name {
            case "play":
                self.audioManager?.play()
                
            // Through `PlayerManager`, which closes the listening segment and pushes the final position. A pause can reach
            // a phone that is already paused, which it leaves alone.
            case "pause":
                self.playerManager?.pauseIfMeantToPlay(source: "watch")
                
            // Through `PlayerManager`, which closes the open listening segment before the
            // jump and reopens it at the target. `AudioManager` alone left the segment's
            // start behind, so the skip was counted as listened content.
            case "skipForward":
                // The phone's loaded show's distance, not the global the Watch's own playback uses.
                self.playerManager?.seekRelative(seconds: Double(self.audioManager?.skipIntervals.forward ?? SkipIntervals.fallback.forward))
                
            case "skipBackward":
                self.playerManager?.seekRelative(seconds: -Double(self.audioManager?.skipIntervals.backward ?? SkipIntervals.fallback.backward))
                
            case "remove_from_queue":
                if let episodeId = command.episodeId {
                    self.onCustomCommand?("remove_from_queue", ["episodeId": episodeId])
                }
                
            case "mark_as_played":
                if let episodeId = command.episodeId {
                    // Forward `sentAt` (the watch's observation time, see
                    // `WatchWireFormat.encodeAction`) through this second hop instead of
                    // rebuilding a payload that silently drops it — the app-level
                    // `onCustomCommand` handler needs it to stamp the completion with
                    // the observed instant, not this receipt time.
                    var payload: [String: Any] = ["episodeId": episodeId]
                    if let sentAt = command.sentAt {
                        payload["sentAt"] = sentAt
                    }
                    // A feed-check episode names its feed, so the app can keep the action
                    // until a refresh brings the episode in.
                    if let feedUrl = command.feedUrl {
                        payload["feedUrl"] = feedUrl
                    }
                    self.onCustomCommand?("mark_as_played", payload)
                }
                
            case "refresh_queue":
                self.onCustomCommand?("refresh_queue", [:])
                
            case "playQueue":
                self.audioManager?.play()
                
            case "playLatest":
                if let podcastName = command.podcastName {
                    self.onCustomCommand?("playLatest", ["podcastName": podcastName])
                }
                
            case "update_progress":
                if let episodeId = command.episodeId,
                   let position = command.position {
                    // Forward the watch's `sentAt` — the instant it OBSERVED this
                    // position — for the same reason as `mark_as_played` above. This
                    // hop rebuilding the payload by hand is what dropped it.
                    var payload: [String: Any] = [
                        "episodeId": episodeId,
                        "position": position,
                    ]
                    if let sentAt = command.sentAt {
                        payload["sentAt"] = sentAt
                    }
                    // A feed-check episode names its feed, so the app can keep the action
                    // until a refresh brings the episode in.
                    if let feedUrl = command.feedUrl {
                        payload["feedUrl"] = feedUrl
                    }
                    self.onCustomCommand?("update_progress", payload)
                }
                
            case "request_library":
                self.onCustomCommand?("request_library", [:])
                
            case "request_episodes":
                if let feedUrl = command.feedUrl {
                    self.onCustomCommand?("request_episodes", ["feedUrl": feedUrl])
                }
                
            case "request_recent_episodes":
                self.onCustomCommand?("request_recent_episodes", [:])

            // The watch is downloading the episode itself, or no longer wants it.
            case WatchPhoneTransfer.cancelCommand:
                guard let episodeId = command.episodeId else {
                    self.logger.warning("cancel_episode_file without an episode id: nothing cancelled")
                    return
                }
                self.cancelledEpisodeFiles.insert(episodeId)
                self.session.cancelQueuedFiles { $0["id"] as? String == episodeId }
                self.logger.info("Cancelled the file transfer of \(episodeId) for the watch")

            default:
                self.logger.warning("Unknown watch command: \(command.name)")
            }
        }
    }
}
#endif
#endif
