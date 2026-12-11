import Foundation
import os
import WidgetKit
#if canImport(ActivityKit)
import ActivityKit
#endif
#if canImport(UIKit)
import UIKit
#endif

/// Service that manages iOS Live Activities / Dynamic Island for podcast playback.
///
/// Uses shared UserDefaults via App Group to pass data to the widget extension.
/// Button taps on the Dynamic Island are received via URL scheme (yourpods://action/...)
/// and forwarded to a callback so PlayerManager can route them to play/pause/skip.
///
final class LiveActivityService {
    // Concurrency-safety: never-reassigned `let`; its mutable state (`currentActivityId`, `initialized`,
    // `onAction`) is used only by YourPodsApp (init, URL handler) and the @MainActor PlayerManager.
    // Its Task bodies capture only `activity`, `logger` and copied values, never `self`.
    nonisolated(unsafe) static let shared = LiveActivityService()
    
    private let logger = Logger(subsystem: "com.yourpods", category: "LiveActivity")
    
    static let appGroupId = "group.com.asecretcompany.yourpods"
    static let urlScheme = "yourpods"
    
    private var currentActivityId: String?
    private var initialized = false
    
    /// Callback invoked when a button on the Dynamic Island is tapped.
    /// The action will be one of: "togglePlay", "skipForward", "skipBackward"
    var onAction: ((String) -> Void)?
    
    private let sharedDefaults: UserDefaults?
    
    private init() {
        sharedDefaults = UserDefaults(suiteName: Self.appGroupId)
        #if os(iOS)
        widgetArtwork = WidgetArtworkPipeline(
            containerURL: FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: Self.appGroupId),
            store: .shared)
        #endif
    }

    #if os(iOS)
    /// Resolves, persists and cleans up the Home Screen widget's artwork files off the main actor.
    private let widgetArtwork: WidgetArtworkPipeline

    /// A service over its own container directory and widget store, for tests.
    init(widgetContainerURL: URL?, widgetStore: ComplicationDataStore,
         download: @escaping @Sendable (URL) async -> Data?,
         reload: @escaping @Sendable (String) -> Void = WidgetArtworkPipeline.liveReload,
         clock: @escaping @Sendable () -> Date = { Date() }) {
        sharedDefaults = nil
        widgetArtwork = WidgetArtworkPipeline(containerURL: widgetContainerURL, store: widgetStore, download: download,
                                              reload: reload, clock: clock)
    }

    /// Test seam: returns once every artwork resolution and directory cleanup started so far has finished
    /// (including the republish each resolution triggers).
    @MainActor func waitForPendingResolutions() async { await widgetArtwork.waitForPendingWork() }

    /// Test seam: how many times the container directory has been listed for cleanup.
    var widgetCleanupRuns: Int { widgetArtwork.cleanupRuns }
    #endif

    // MARK: - Init
    
    func initialize() {
        #if os(iOS)
        guard !initialized else { return }
        initialized = true
        logger.info("LiveActivityService initialized")
        #endif
    }
    
    // MARK: - URL Scheme Handling
    
    /// Call from SceneDelegate/AppDelegate when receiving a yourpods:// URL
    func handleURL(_ url: URL) {
        guard url.scheme == Self.urlScheme,
              url.host == "action" else { return }
        
        // Remove leading slash from path
        let path = url.path
        let action = path.hasPrefix("/") ? String(path.dropFirst()) : path
        
        guard !action.isEmpty else { return }
        
        logger.info("Live Activity action: \(action)")
        onAction?(action)
    }
    
    // MARK: - Activity Lifecycle
    
    func startActivity(
        episodeTitle: String,
        podcastName: String,
        artUrl: String?,
        isPlaying: Bool,
        positionSeconds: Int,
        durationSeconds: Int
    ) {
        #if os(iOS)
        guard initialized else { return }
        
        // If already active, update instead
        if currentActivityId != nil {
            updateActivity(
                episodeTitle: episodeTitle,
                podcastName: podcastName,
                artUrl: artUrl,
                isPlaying: isPlaying,
                positionSeconds: positionSeconds,
                durationSeconds: durationSeconds
            )
            return
        }
        
        let attributes = LiveActivitiesAppAttributes()
        let contentState = LiveActivitiesAppAttributes.ContentState()
        
        // Write data to shared UserDefaults (widget reads from here)
        writeToSharedDefaults(
            activityId: attributes.id,
            episodeTitle: episodeTitle,
            podcastName: podcastName,
            artUrl: artUrl,
            isPlaying: isPlaying,
            positionSeconds: positionSeconds,
            durationSeconds: durationSeconds
        )
        
        do {
            let activity = try Activity.request(
                attributes: attributes,
                content: .init(state: contentState, staleDate: nil),
                pushType: nil
            )
            currentActivityId = activity.id
            logger.info("Created activity \(activity.id)")
        } catch {
            logger.error("Error creating activity: \(error.localizedDescription)")
        }
        #endif
    }
    
    func updateActivity(
        episodeTitle: String,
        podcastName: String,
        artUrl: String?,
        isPlaying: Bool,
        positionSeconds: Int,
        durationSeconds: Int
    ) {
        #if os(iOS)
        guard initialized else { return }
        
        if currentActivityId == nil {
            startActivity(
                episodeTitle: episodeTitle,
                podcastName: podcastName,
                artUrl: artUrl,
                isPlaying: isPlaying,
                positionSeconds: positionSeconds,
                durationSeconds: durationSeconds
            )
            return
        }
        
        // Find the running activity and update shared UserDefaults
        for activity in Activity<LiveActivitiesAppAttributes>.activities {
            if activity.id == currentActivityId {
                writeToSharedDefaults(
                    activityId: activity.attributes.id,
                    episodeTitle: episodeTitle,
                    podcastName: podcastName,
                    artUrl: artUrl,
                    isPlaying: isPlaying,
                    positionSeconds: positionSeconds,
                    durationSeconds: durationSeconds
                )
                
                Task {
                    let contentState = LiveActivitiesAppAttributes.ContentState()
                    await activity.update(.init(state: contentState, staleDate: nil))
                }
                break
            }
        }
        #endif
    }
    
    func endActivity() {
        #if os(iOS)
        guard initialized, let activityId = currentActivityId else { return }
        
        for activity in Activity<LiveActivitiesAppAttributes>.activities {
            if activity.id == activityId {
                let logger = logger  // the Task captures this copy, not `self`
                Task {
                    await activity.end(nil, dismissalPolicy: .immediate)
                    logger.info("Ended activity \(activityId)")
                }
                break
            }
        }
        currentActivityId = nil
        #endif
    }
    
    // MARK: - Shared UserDefaults (Widget reads from here)
    
    private func writeToSharedDefaults(
        activityId: UUID,
        episodeTitle: String,
        podcastName: String,
        artUrl: String?,
        isPlaying: Bool,
        positionSeconds: Int,
        durationSeconds: Int
    ) {
        let prefix = "\(activityId)_"
        let progressFraction = durationSeconds > 0 ? Double(positionSeconds) / Double(durationSeconds) : 0.0
        
        sharedDefaults?.set(episodeTitle, forKey: "\(prefix)episodeTitle")
        sharedDefaults?.set(podcastName, forKey: "\(prefix)podcastName")
        sharedDefaults?.set(isPlaying, forKey: "\(prefix)isPlaying")
        sharedDefaults?.set(positionSeconds, forKey: "\(prefix)positionSeconds")
        sharedDefaults?.set(durationSeconds, forKey: "\(prefix)durationSeconds")
        sharedDefaults?.set(progressFraction, forKey: "\(prefix)progressFraction")
        
        if let artUrl, !artUrl.isEmpty {
            // Download artwork to shared container for widget access
            downloadArtwork(url: artUrl, key: "\(prefix)artUri")
        }
    }
    
    /// Download artwork and save to shared App Group container.
    private func downloadArtwork(url: String, key: String) {
        guard let artURL = URL(string: url) else { return }
        
        // Concurrency-safety: UserDefaults is documented as safe to use from any thread, and this
        // binding is never reassigned; it keeps the unstructured Task from capturing `self`.
        nonisolated(unsafe) let sharedDefaults = sharedDefaults
        let logger = logger
        Task {
            do {
                var uaRequest = URLRequest(url: artURL)
                uaRequest.applyYourPodsUserAgent()
                let (data, _) = try await URLSession.shared.data(for: uaRequest)
                
                // Save to shared container
                if let containerURL = FileManager.default.containerURL(
                    forSecurityApplicationGroupIdentifier: Self.appGroupId
                ) {
                    let imageFile = containerURL.appendingPathComponent("live_activity_art.jpg")
                    try data.write(to: imageFile, options: .atomic)
                    sharedDefaults?.set(imageFile.path, forKey: key)
                }
            } catch {
                logger.error("Failed to download artwork: \(error.localizedDescription)")
            }
        }
    }
    
    #if os(iOS)
    /// Stable, filesystem-safe per-episode filename for widget artwork.
    /// Per-episode names mean the widget never reads a half-written or stale
    /// fixed file, and a fresh path string forces WidgetKit to re-decode.
    static func widgetArtFilename(for episodeId: String) -> String {
        var safe = String(episodeId.unicodeScalars.map { scalar in
            (CharacterSet.alphanumerics.contains(scalar) || scalar == "-" || scalar == "_")
                ? Character(scalar) : "_"
        })
        if safe.count > 100 { safe = String(safe.suffix(100)) }
        return "widget_art_\(safe).jpg"
    }
    #endif
    
    // MARK: - Home Screen Widget Data
    
    /// Write current playback state and Up Next queue to shared data store
    /// so the Home Screen widget can display it.
    ///
    /// - Parameters:
    ///   - episodeTitle: Title of the currently playing episode, or nil if nothing playing
    ///   - podcastName: Name of the current podcast
    ///   - artworkPath: Local file path to artwork in the shared container
    ///   - artworkUrl: Remote URL to download artwork from (used when artworkPath is nil)
    ///   - isPlaying: Whether playback is active
    ///   - positionSeconds: Current playback position
    ///   - durationSeconds: Total episode duration
    ///   - upNextItems: Queue items for the large widget's Up Next list
    ///   - reloadTimeline: Whether to trigger a WidgetCenter timeline reload.
    ///     Pass `false` during periodic progress updates — the widget's single
    ///     timeline entry advances its progress bar on its own clock. Such a push is
    ///     written only when something besides the position changed, the position
    ///     strayed from that clock (then the widget is reloaded too), or it moved by
    ///     `WidgetArtworkPipeline.tickWriteStep`.
    func updateWidgetData(
        episodeTitle: String?,
        podcastName: String?,
        artworkPath: String?,
        artworkUrl: String? = nil,
        episodeId: String? = nil,
        isPlaying: Bool,
        positionSeconds: Int,
        durationSeconds: Int,
        upNextItems: [(title: String, podcastTitle: String, artworkPath: String?, artworkUrl: String?, episodeId: String?)],
        reloadTimeline: Bool = true
    ) {
        #if os(iOS)
        // The artwork FILES are resolved off the main actor (`WidgetArtworkPipeline`), keyed by episode id: this call
        // runs on the main actor, from `PlayerManager.pushWidgetUpdate`, on every state change and on the ~5 s
        // progress tick, so it publishes only what is already known and starts what is not. An explicit caller-provided
        // path always wins. The per-episode file name also forces WidgetKit to re-decode rather than reuse a cached
        // decode of a stale fixed path (the old "reuse widget_art.jpg if it exists" fallback is gone: it showed the
        // previous episode's artwork after auto-advance).
        widgetArtwork.publish(WidgetArtworkPipeline.Push(
            episodeTitle: episodeTitle,
            podcastName: podcastName,
            explicitArtworkPath: artworkPath,
            episodeId: episodeId,
            artworkUrl: artworkUrl,
            isPlaying: isPlaying,
            positionSeconds: positionSeconds,
            durationSeconds: durationSeconds,
            upNext: upNextItems.map {
                WidgetArtworkPipeline.UpNext(title: $0.title, podcastTitle: $0.podcastTitle,
                                             explicitArtworkPath: $0.artworkPath,
                                             episodeId: $0.episodeId, artworkUrl: $0.artworkUrl)
            }), reloadTimeline: reloadTimeline)

        logger.debug("Updated widget data: \(episodeTitle ?? "nil"), playing=\(isPlaying), queue=\(upNextItems.count), reload=\(reloadTimeline)")
        #endif
    }

    
    /// Tells the Home Screen widget and the Live Activity how far the listener's skip buttons move,
    /// so their glyphs, VoiceOver labels and optimistic positions match the app. Called at launch and
    /// when the listener changes an interval, never from the playback tick; an unchanged pair costs
    /// nothing, and the widget reloads only when it changed.
    func updateWidgetSkipIntervals(forward: Int, backward: Int) {
        #if os(iOS)
        if ComplicationDataStore.shared.writeSkipIntervals(WidgetSkipIntervals(forward: forward, backward: backward)) {
            WidgetCenter.shared.reloadTimelines(ofKind: "YourPodsPlayback")
        }
        #endif
    }

    /// Clear widget data when playback stops.
    func clearWidgetData() {
        #if os(iOS)
        widgetArtwork.clear()
        logger.debug("Cleared widget data")
        #endif
    }
    
    func dispose() {
        endActivity()
    }
}

#if os(iOS)
// MARK: - Widget artwork pipeline

/// Resolves the Home Screen widget's artwork files off the main actor and keeps the container tidy.
///
/// `LiveActivityService.updateWidgetData` is called on the main actor, from `PlayerManager.pushWidgetUpdate`, on every
/// playback state change and on the ~5 s progress tick. It used to resolve artwork inline for the now-playing item and
/// four up-next items: an ImageIO decode of the cached image, a JPEG re-encode, an atomic write, a `containerURL`
/// lookup per item, and a directory listing per call; on a miss it downloaded the cover and cached the full-size decode
/// at cost 0.
///
/// Now `publish` only reads an in-memory map of the paths already confirmed and writes the `ComplicationData`. An
/// episode whose file is not yet known is resolved once, by a background task keyed by its id (further pushes join it;
/// a failed fetch is not retried for `retryDelay`): the file already in the container, else the shared disk cache's
/// raw bytes copied as they are, else (rarely) a JPEG encode of the in-memory image, else a download that is decoded
/// with ImageIO's bounded decode only to prove it is an image and to seed the memory cache with a real cost, and is
/// written as received. When a path becomes known the data is republished on the main actor. The container directory
/// is listed only when the set of visible episodes changes. File names and format are what the widget extension
/// already reads (`LiveActivityService.widgetArtFilename`).
// Concurrency-safety: every stored property is a `let` (the container URL, the store, the download closure, the lock
// and the logger) except the `State` behind `state`'s lock. File writes and the cleanup pass are serialized by
// `fileLock`, always taken before `state`'s lock, never the reverse, and never on the main actor.
final class WidgetArtworkPipeline: @unchecked Sendable {
    struct Artwork: Hashable, Sendable {
        let episodeId: String
        let url: String
    }

    struct UpNext: Sendable {
        var title: String
        var podcastTitle: String
        var explicitArtworkPath: String?
        var episodeId: String?
        var artworkUrl: String?
    }

    /// One `updateWidgetData` call.
    struct Push: Sendable {
        var episodeTitle: String?
        var podcastName: String?
        var explicitArtworkPath: String?
        var episodeId: String?
        var artworkUrl: String?
        var isPlaying: Bool
        var positionSeconds: Int
        var durationSeconds: Int
        var upNext: [UpNext]

        /// The covers this push needs a file for. An explicit path needs nothing.
        var wanted: [Artwork] {
            var result: [Artwork] = []
            if explicitArtworkPath == nil, let episodeId, let artworkUrl, !artworkUrl.isEmpty {
                result.append(Artwork(episodeId: episodeId, url: artworkUrl))
            }
            for item in upNext where item.explicitArtworkPath == nil {
                if let episodeId = item.episodeId, let url = item.artworkUrl, !url.isEmpty {
                    result.append(Artwork(episodeId: episodeId, url: url))
                }
            }
            return result
        }

        /// Every episode the widget shows, whether or not it has artwork: the files to keep.
        var visibleEpisodeIds: Set<String> {
            Set(([episodeId] + upNext.map(\.episodeId)).compactMap { $0 })
        }
    }

    private struct Flight {
        let token: UUID
        let task: Task<Void, Never>
    }

    private struct State {
        /// Episode id -> the artwork file confirmed to exist for it.
        var known: [String: String] = [:]
        var inFlight: [String: Flight] = [:]
        var retryAfter: [String: Date] = [:]
        var visibleIds: Set<String> = []
        var lastPush: Push?
        /// What the Lock Screen widgets were last reloaded for; see `write`.
        var lastLockScreen: ComplicationData?
        /// What the store last persisted from this pipeline; the progress tick compares against it.
        var lastWritten: ComplicationData?
        var cleanup: Task<Void, Never>?
        var cleanupRuns = 0
    }

    /// How far the position must move before a progress tick (a `reloadTimeline: false` push) that agrees with the
    /// widget's clock is written again, so a cold read of the store is never more than this stale.
    static let tickWriteStep = 30

    /// How far a tick may stray from where the widget's clock puts it before the widget is corrected. The clock runs
    /// at 1x from the write time (`PlaybackTimelinePlan`), and the tick is the only push a seek or skip makes
    /// (`PlayerManager.seek` pushes nothing), so a seek, or a non-1x speed drifting this far, shows up here. Every
    /// skip interval the app offers is at least 5 s; 10 s keeps a 1.5x listener to one correction per ~20 s.
    static let tickDriftTolerance = 10

    enum TickDecision: Equatable {
        /// Agrees with the widget's clock and moved less than `tickWriteStep`: no app-group write.
        case skip
        /// Write it; the widget's clock is still right, so no reload.
        case write
        /// The widget's clock is wrong (a seek, speed drift): write it and reload the widget so it re-anchors.
        case writeAndReload
    }

    /// What to do with a progress tick `new`, given what was last written. The widget projects `last`'s position at
    /// 1x from `last.lastUpdated` while playing, and holds it while paused.
    static func tickDecision(_ new: ComplicationData, since last: ComplicationData) -> TickDecision {
        var aligned = new
        aligned.positionSeconds = last.positionSeconds
        guard aligned.isMateriallyEqual(to: last) else { return .write }
        let elapsed = last.isPlaying ? max(0, new.lastUpdated.timeIntervalSince(last.lastUpdated)) : 0
        let projected = Double(last.positionSeconds) + elapsed
        if abs(Double(new.positionSeconds) - projected) >= Double(tickDriftTolerance) { return .writeAndReload }
        return abs(new.positionSeconds - last.positionSeconds) < tickWriteStep ? .skip : .write
    }

    /// How long a failed fetch for an episode is left alone: the progress tick must not become a request loop.
    static let retryDelay: TimeInterval = 60

    static let liveDownload: @Sendable (URL) async -> Data? = { url in
        do {
            return try await URLSession.shared.data(for: AudioManager.artworkRequest(for: url)).0
        } catch {
            return nil
        }
    }

    private static let widgetKind = "YourPodsPlayback"
    /// The iPhone Lock Screen widgets (`YourPodsComplicationWidget`: circular, inline, rectangular). Their timeline
    /// policy is `.never`, so they change only when the app reloads them.
    static let lockScreenKind = "YourPodsComplication"

    /// Asks WidgetKit to reload one widget kind's timeline.
    static let liveReload: @Sendable (String) -> Void = { WidgetCenter.shared.reloadTimelines(ofKind: $0) }

    private let containerURL: URL?
    private let store: ComplicationDataStore
    private let download: @Sendable (URL) async -> Data?
    private let reload: @Sendable (String) -> Void
    /// The time a write is stamped with (`ComplicationData.lastUpdated`); injectable for tests.
    private let clock: @Sendable () -> Date
    private let state = OSAllocatedUnfairLock(initialState: State())
    private let fileLock = NSLock()
    private let logger = Logger(subsystem: "com.yourpods", category: "LiveActivity")

    /// `containerURL` is resolved once by the owner and cached here, not looked up per item.
    init(containerURL: URL?, store: ComplicationDataStore,
         download: @escaping @Sendable (URL) async -> Data? = WidgetArtworkPipeline.liveDownload,
         reload: @escaping @Sendable (String) -> Void = WidgetArtworkPipeline.liveReload,
         clock: @escaping @Sendable () -> Date = { Date() }) {
        self.containerURL = containerURL
        self.store = store
        self.download = download
        self.reload = reload
        self.clock = clock
    }

    var cleanupRuns: Int { state.withLock { $0.cleanupRuns } }

    // MARK: Publishing (main actor, no file or image work)

    func publish(_ push: Push, reloadTimeline: Bool) {
        // `begin` runs for every push, so `lastPush` (what a republish writes) and the artwork resolution stay current
        // even when the write below is skipped.
        let known = begin(push)
        let data = Self.data(for: push, known: known, at: clock())
        // The ~5 s progress tick: write it only when the widget's clock is wrong (a seek, speed drift) or in
        // `tickWriteStep` steps, not every tick (each write is app-group I/O, the 0xDEAD10CC class). Play, pause and
        // item pushes always write.
        var reloadWidget = reloadTimeline
        if !reloadTimeline, let last = state.withLock({ $0.lastWritten }) {
            switch Self.tickDecision(data, since: last) {
            case .skip: return
            case .write: break
            case .writeAndReload: reloadWidget = true
            }
        }
        write(data)
        if reloadWidget { reload(Self.widgetKind) }
    }

    /// Records the push, starts the resolutions it needs and a cleanup pass if the visible set changed, and returns
    /// the paths known so far.
    private func begin(_ push: Push) -> [String: String] {
        let visible = push.visibleEpisodeIds
        return state.withLock { s in
            s.lastPush = push
            if visible != s.visibleIds {
                s.visibleIds = visible
                for id in s.known.keys where !visible.contains(id) { s.known[id] = nil }
                for (id, flight) in s.inFlight where !visible.contains(id) {
                    flight.task.cancel()
                    s.inFlight[id] = nil
                }
                s.retryAfter = s.retryAfter.filter { visible.contains($0.key) }
                if !visible.isEmpty { scheduleCleanup(&s) }
            }
            let now = Date()
            for artwork in push.wanted where s.known[artwork.episodeId] == nil && s.inFlight[artwork.episodeId] == nil {
                if let until = s.retryAfter[artwork.episodeId], until > now { continue }
                let token = UUID()
                s.inFlight[artwork.episodeId] = Flight(token: token, task: Task.detached(priority: .utility) { [self] in
                    await resolve(artwork, token: token)
                })
            }
            return s.known
        }
    }

    private static func data(for push: Push, known: [String: String], at date: Date) -> ComplicationData {
        func path(explicit: String?, id: String?) -> String? { explicit ?? id.flatMap { known[$0] } }
        return ComplicationData(
            nowPlayingTitle: push.episodeTitle,
            nowPlayingPodcast: push.podcastName,
            isPlaying: push.isPlaying,
            upNextTitle: push.upNext.first?.title,
            upNextPodcast: push.upNext.first?.podcastTitle,
            queueCount: push.upNext.count,
            lastUpdated: date,
            artworkPath: path(explicit: push.explicitArtworkPath, id: push.episodeId),
            positionSeconds: push.positionSeconds,
            durationSeconds: push.durationSeconds,
            upNextItems: push.upNext.map {
                WidgetUpNextItem(title: $0.title, podcastTitle: $0.podcastTitle,
                                 artworkPath: path(explicit: $0.explicitArtworkPath, id: $0.episodeId))
            })
    }

    @discardableResult
    private func write(_ data: ComplicationData) -> Bool {
        // Instrumentation: this app-group UserDefaults write used to fire every ~5s during playback (now only on a
        // `tickWriteStep` of position or a correction, see `publish`) and was the prime suspect for the sustained background
        // disk-write volume. Count only the writes that actually hit disk — the
        // store dedups materially-unchanged burst pushes, so recording unconditionally over-counts the "widget"
        // source and misleads 0xDEAD10CC disk-write triage.
        let wrote = store.write(data)
        if wrote {
            WriteInstrumentation.shared.recordDefaultsWrite(source: "widget")
            // The Lock Screen widgets show title, show, play state and Up Next: reload them only when one of those
            // moved, never for a position tick (their reload budget is WidgetKit's, not ours).
            let lockScreenChanged: Bool = state.withLock { s in
                s.lastWritten = data
                defer { s.lastLockScreen = data }
                guard let previous = s.lastLockScreen else { return true }
                return data.meaningfullyDiffers(from: previous)
            }
            if lockScreenChanged { reload(Self.lockScreenKind) }
        }
        return wrote
    }

    /// Clears the widget when playback stops: empty data now, and the artwork files and in-memory state with it.
    func clear() {
        store.write(.empty)
        state.withLock { s in
            for flight in s.inFlight.values { flight.task.cancel() }
            s.inFlight = [:]
            s.known = [:]
            s.retryAfter = [:]
            s.lastPush = nil
            s.lastLockScreen = nil
            s.lastWritten = nil
            s.visibleIds = []
            scheduleCleanup(&s)
        }
        reload(Self.widgetKind)
        reload(Self.lockScreenKind)
    }

    // MARK: Resolution (background)

    private func resolve(_ artwork: Artwork, token: UUID) async {
        let path = await materialize(artwork)
        let learned: Bool = state.withLock { s in
            guard s.inFlight[artwork.episodeId]?.token == token else { return false }
            s.inFlight[artwork.episodeId] = nil
            guard s.visibleIds.contains(artwork.episodeId), !Task.isCancelled else { return false }
            guard let path else {
                s.retryAfter[artwork.episodeId] = Date().addingTimeInterval(Self.retryDelay)
                return false
            }
            s.known[artwork.episodeId] = path
            s.retryAfter[artwork.episodeId] = nil
            return true
        }
        if learned { await MainActor.run { republish() } }
    }

    /// The path is now known: publish the latest push again with it. The ComplicationData write stays on the main actor.
    @MainActor private func republish() {
        let (push, known) = state.withLock { ($0.lastPush, $0.known) }
        guard let push else { return }
        if write(Self.data(for: push, known: known, at: clock())) { reload(Self.widgetKind) }
    }

    private func destination(for episodeId: String) -> URL? {
        containerURL?.appendingPathComponent(LiveActivityService.widgetArtFilename(for: episodeId))
    }

    private func materialize(_ artwork: Artwork) async -> String? {
        guard let dest = destination(for: artwork.episodeId) else { return nil }
        // Already written for this episode (an earlier launch, a replay): reuse it.
        if FileManager.default.fileExists(atPath: dest.path) { return dest.path }
        // The shared disk cache holds the bytes the Now Playing / list loads already received: copy them as they are.
        if let bytes = ImageCacheStore.shared.loadDataFromDisk(key: artwork.url) {
            return persist(bytes, to: dest, episodeId: artwork.episodeId)
        }
        // Only the memory cache has it (its disk entry was trimmed): encode that bounded image once.
        if let image = ImageCacheStore.shared.cache.object(forKey: artwork.url as NSString),
           let jpeg = image.jpegData(compressionQuality: 0.85) {
            return persist(jpeg, to: dest, episodeId: artwork.episodeId)
        }
        guard !Task.isCancelled, let url = URL(string: artwork.url), let bytes = await download(url),
              let image = ImageCacheStore.downsampledImage(from: bytes, maxPixelSize: ImageCacheStore.maxPixelSize)
        else { return nil }
        // Bytes that decode are an image: seed both caches (the memory entry with a real cost) and the widget file.
        ImageCacheStore.shared.saveDataToDisk(bytes, key: artwork.url)
        ImageCacheStore.shared.cache.setObject(image, forKey: artwork.url as NSString,
                                               cost: ImageCacheStore.decodedByteCost(of: image))
        return persist(bytes, to: dest, episodeId: artwork.episodeId)
    }

    /// Writes only while the episode is still visible, under the file lock, so a cleanup pass cannot delete a file
    /// that was just written for a newly visible episode and no orphan is left for one that has gone.
    private func persist(_ bytes: Data, to dest: URL, episodeId: String) -> String? {
        fileLock.lock()
        defer { fileLock.unlock() }
        guard state.withLock({ $0.visibleIds.contains(episodeId) }) else { return nil }
        do {
            try bytes.write(to: dest, options: .atomic)
            return dest.path
        } catch {
            logger.error("Failed to write widget artwork: \(error.localizedDescription)")
            return nil
        }
    }

    // MARK: Cleanup (background)

    /// Lists the container and removes artwork for episodes no longer shown. Reads the visible set when it runs, under
    /// the file lock, never a stale copy captured when it was scheduled.
    private func scheduleCleanup(_ s: inout State) {
        s.cleanupRuns += 1
        s.cleanup = Task.detached(priority: .utility) { [self] in cleanUpContainer() }
    }

    private func cleanUpContainer() {
        guard let containerURL else { return }
        fileLock.lock()
        defer { fileLock.unlock() }
        let keep = Set(state.withLock { $0.visibleIds }.map(LiveActivityService.widgetArtFilename(for:)))
        let fm = FileManager.default
        guard let names = try? fm.contentsOfDirectory(atPath: containerURL.path) else { return }
        for name in names where name.hasPrefix("widget_art") && name.hasSuffix(".jpg") && !keep.contains(name) {
            try? fm.removeItem(at: containerURL.appendingPathComponent(name))
        }
    }

    // MARK: Test seam

    /// Returns once every resolution started so far, and the latest cleanup pass, has finished.
    func waitForPendingWork() async {
        while true {
            let (flights, cleanup) = state.withLock { s in (s.inFlight.values.map(\.task), s.cleanup) }
            if flights.isEmpty {
                await cleanup?.value
                return
            }
            for flight in flights { await flight.value }
        }
    }
}
#endif

// MARK: - LiveActivitiesAppAttributes (shared with widget extension)
// When building as SPM/main app, this provides the type.
// The widget extension has its own copy.

#if os(iOS)
import ActivityKit

struct LiveActivitiesAppAttributes: ActivityAttributes, Identifiable {
    public typealias LiveDeliveryData = ContentState
    
    public struct ContentState: Codable, Hashable { }
    
    var id = UUID()
}
#endif
