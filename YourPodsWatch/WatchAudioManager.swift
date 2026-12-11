import Foundation
import AVFoundation
import MediaPlayer
import WatchKit
import os
import CoreMedia

/// Persistent audio manager for the watch app.
/// Owns the AVPlayer and survives view lifecycle — the key fix for background playback.
/// Injected at the app root via @StateObject / .environmentObject().
// Concurrency-safety: published state is written on the main queue: observers use queue: .main, play() hops
// via Task { @MainActor }, the 1 Hz timer runs on the main run loop; the @Sendable remote-command handlers
// in setupRemoteCommands() assume main delivery (undocumented).
class WatchAudioManager: NSObject, ObservableObject, @unchecked Sendable {
    
    // MARK: - Singleton
    /// Singleton — survives SwiftUI App struct recreation during background wakes.
    /// Without this, watchOS creates new managers on background wake while
    /// WCSession.delegate still points to the old instance → split-brain freeze.
    static let shared = WatchAudioManager()
    
    // MARK: - Published State
    
    @Published private(set) var currentEpisode: WatchEpisode?
    @Published private(set) var isPlaying = false
    @Published private(set) var progress: Double = 0
    @Published private(set) var playbackSource: PlaybackSource = .none
    @Published private(set) var statusText: String = WatchStatusText.noEpisode
    @Published private(set) var hasSetupAudio = false

    /// Watch-local speed override. nil = follow the phone's synced speed.
    @Published private(set) var speedOverride: Double? =
        UserDefaults.standard.object(forKey: "watchSpeedOverride") as? Double

    /// Active sleep timer, if any. nil = no timer running.
    @Published private(set) var sleepTimer: WatchSleepTimerModel? = nil

    // MARK: - Dependencies
    
    /// Set by YourPodsWatchApp after both managers are initialized.
    weak var sessionManager: WatchSessionManager?
    
    // MARK: - Private
    
    private var player: AVPlayer?
    /// Resolves a protected feed's stream before its login is attached. Public streams never
    /// use it.
    private let urlResolver = URLResolver()
    /// Asks, with no login, whether a protected feed's audio on another host wants one. Public
    /// streams and audio on the feed's own host never use it.
    private let loginProbe = EnclosureLoginProbe()
    /// Bumped by every `play(episode:)` that reaches the player and by `stop()`, so a protected stream whose redirect
    /// resolve a newer play or a Stop overtook doesn't start after it. Main queue only: `play(episode:)` and `stop()`
    /// run on main (both write published state synchronously) and bump it there, and play's `Task { @MainActor }`
    /// reads it.
    private var playGeneration: UInt = 0
    private var timer: Timer?
    private var lastSyncTime = Date()
    private var bufferStallStart: Date?
    private let maxBufferStallSeconds: TimeInterval = 30
    private var remoteCommandsConfigured = false
    private var lastPublishedProgress: Double?
    private var lastNowPlayingUpdate: Date?
    /// Now Playing artwork already decoded, and the URL it came from. Survives
    /// an auto-advance on purpose: the next episode of the same show usually
    /// has the same artwork. Main actor only.
    private var cachedArtwork: (url: URL, artwork: MPMediaItemArtwork)?
    /// Artwork URLs that would not load this session. `cachedArtwork` records
    /// only successes, so without this a dead URL is requested again on every
    /// play and auto-advance. Bounded, and cleared on `stop()`. Main actor only.
    private var failedArtworkURLs: Set<URL> = []
    private var artworkFetchTask: Task<Void, Never>?
    private var endOfTrackObserver: Any?

    /// Observers for background/foreground lifecycle notifications.
    private var backgroundObserver: Any?
    private var foregroundObserver: Any?

    /// Set by the lifecycle observers. play()/auto-advance in the background
    /// must NOT start the 1Hz UI timer — it would run for the rest of the
    /// session, burning battery with the screen off.
    private var isInBackground = false

    private let logger = Logger(subsystem: "com.yourpods", category: "WatchAudio")

    /// Check if battery is too low for streaming
    private var isBatteryTooLow: Bool {
        let device = WKInterfaceDevice.current()
        return device.batteryLevel >= 0 && device.batteryLevel < 0.10
    }

    override init() {
        super.init()
        // Enable once — the computed property above is a pure read. Re-enabling
        // on every check was redundant (and each call briefly wakes the battery
        // sensor on watchOS).
        WKInterfaceDevice.current().isBatteryMonitoringEnabled = true
        setupLifecycleObservers()
    }
    
    deinit {
        timer?.invalidate()
        artworkFetchTask?.cancel()
        if let observer = endOfTrackObserver {
            NotificationCenter.default.removeObserver(observer)
        }
        if let bg = backgroundObserver { NotificationCenter.default.removeObserver(bg) }
        if let fg = foregroundObserver { NotificationCenter.default.removeObserver(fg) }
    }
    
    // MARK: - Lifecycle Observers (CAROUSEL Watchdog Fix)
    
    /// Observe background/foreground transitions to manage the progress timer.
    ///
    /// CAROUSEL FIX: When the app is suspended, timer fires accumulate.
    /// On resume, they all fire in a burst — overwhelming the main thread
    /// and triggering a watchdog kill. By suspending the timer on background
    /// entry and resuming on foreground, we eliminate the burst.
    private func setupLifecycleObservers() {
        backgroundObserver = NotificationCenter.default.addObserver(
            forName: WKApplication.willResignActiveNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            guard let self else { return }
            self.isInBackground = true
            self.logger.debug("App entering background — suspending progress timer")
            self.stopTimer()
        }

        foregroundObserver = NotificationCenter.default.addObserver(
            forName: WKApplication.didBecomeActiveNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            guard let self else { return }
            self.isInBackground = false
            if self.isPlaying {
                self.logger.debug("App returning to foreground — resuming progress timer")
                self.startTimer()
                self.updateProgress()  // Sync progress immediately on resume
            }
        }
    }
    
    // MARK: - Speed

    /// Resolved playback speed: watch-local override wins, else the phone-synced speed.
    var currentEffectiveSpeed: Double {
        WatchSpeedPolicy.effectiveSpeed(override: speedOverride,
                                        phoneSpeed: sessionManager?.playbackSpeed ?? 1.0)
    }

    func setSpeedOverride(_ speed: Double?) {
        speedOverride = speed
        if let speed { UserDefaults.standard.set(speed, forKey: "watchSpeedOverride") }
        else { UserDefaults.standard.removeObject(forKey: "watchSpeedOverride") }
        if isPlaying { player?.rate = Float(currentEffectiveSpeed) }
    }

    // MARK: - Sleep Timer

    func setSleepTimer(_ timer: WatchSleepTimerModel?) {
        sleepTimer = timer
        logger.info("Sleep timer set: \(String(describing: timer))")
    }

    // MARK: - Play

    func play(episode: WatchEpisode) {
        statusText = WatchStatusText.settingUp
        var urlToPlay: URL?
        
        // 1. Try Local File
        if let localPath = episode.localPath {
            let docURL = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
            let fileURL = docURL.appendingPathComponent(localPath)
            if FileManager.default.fileExists(atPath: fileURL.path) {
                playbackSource = .local
                urlToPlay = fileURL
            }
        }
        
        // 2. Fallback to Stream
        if urlToPlay == nil {
            if let streamUrl = episode.streamUrl, let remote = URL(string: streamUrl) {
                if isBatteryTooLow {
                    playbackSource = .none
                    statusText = WatchStatusText.batteryLow
                    // A play that bails still supersedes an earlier one still waiting below.
                    playGeneration &+= 1
                    return
                }
                playbackSource = .streaming
                urlToPlay = remote
            } else {
                playbackSource = .none
                statusText = WatchStatusText.noAudioSource
                // A play that bails still supersedes an earlier one still waiting below.
                playGeneration &+= 1
                return
            }
        }
        
        guard let url = urlToPlay else { return }

        // Stop existing playback
        stopTimer()
        player?.pause()

        // Every play that gets this far bumps it, local and public ones included, so any newer play supersedes a
        // protected stream still resolving below.
        playGeneration &+= 1
        let generation = playGeneration
        // Taken now, not after an await: a newer play overwrites `playbackSource` meanwhile. A local file never reads
        // the Keychain.
        let streamFeedUrl = url.isFileURL ? nil : episode.feedUrl

        Task { @MainActor [weak self] in
            guard let self else { return }
            do {
                let session = AVAudioSession.sharedInstance()
                try session.setCategory(.playback, mode: .default, policy: .longFormAudio)
                // watchOS requires async activation for .longFormAudio: it selects
                // (or prompts for) the mandatory Bluetooth route. Synchronous
                // setActive(true) just throws when no route is connected.
                _ = try await session.activate(options: [])
                var streamURL = url
                var authHeaders: [String: String]?
                // A feed with a login, mirroring AudioManager.playEpisode: resolve the
                // redirect chain with the login first, then attach the login only where RedirectAuthPolicy lets it
                // follow that chain. On the raw enclosure URL it would reach every cross-host tracking hop (the
                // August 2026 bug). A feed without one skips all of this and plays as it always has.
                if let feedUrl = streamFeedUrl,
                   let credential = await Task.detached(operation: {
                       WatchFeedCredentialStore.shared.credential(forFeedUrl: feedUrl)
                   }).value {
                    // Audio on another host gets the login only when that host asks for it: one
                    // probe with no login decides. Audio on the feed's own host, and a host that answered 401, take
                    // the login path below; any other answer streams with no login. `url` is the address actually
                    // contacted (the payload already applied P3), so the route compares that host.
                    var takesLoginPath = true
                    if StreamLoginPolicy.route(feedURL: feedUrl, audioURL: url.absoluteString) == .otherHost {
                        let target = StreamLoginPolicy.target(after: await self.loginProbe.probe(url.absoluteString),
                                                              audioURL: url.absoluteString)
                        // The probe can wait up to its 5 s timeout. A play superseded meanwhile stops here, before the
                        // asked path's resolve sends the login.
                        guard self.playGeneration == generation else {
                            self.logger.info("dropped a play during its login probe: a newer play or Stop superseded it: \(episode.id)")
                            return
                        }
                        takesLoginPath = target.sendsLogin
                        // Never the URL. On the asked path the line below it says whether the login actually went.
                        if target.sendsLogin {
                            self.logger.info("⟦watch-logins⟧ streaming \(episode.id) on its login path: otherHostAsked")
                        } else if target.isResolved {
                            // The probe already followed the open chain to its end, so the resolve is skipped.
                            streamURL = URL(string: target.url) ?? url
                            authHeaders = nil
                            self.logger.info("⟦watch-logins⟧ streaming \(episode.id) without its login: otherHostOpen")
                        } else {
                            streamURL = url
                            authHeaders = nil
                            self.logger.info("⟦watch-logins⟧ streaming \(episode.id) without its login: otherHostUnknown")
                        }
                    }
                    if takesLoginPath {
                        // nil when the resolve failed or timed out (5 s). Then the chain is unknown, and AVFoundation
                        // would follow it carrying any header it got, so the original URL streams with no login
                        // (stricter than the iPhone's offline branch).
                        let resolved = await self.urlResolver.resolveUrlIfPossible(
                            url.absoluteString, headers: ["Authorization": credential.basicAuthHeader])
                        let resolvedURL = resolved.flatMap { URL(string: $0) }
                        streamURL = resolvedURL ?? url
                        authHeaders = WatchAuthPolicy.streamingHeaders(credential: credential, requested: url,
                                                                       resolved: resolvedURL)
                        // Always say why the login was dropped; never the URL.
                        if authHeaders != nil {
                            self.logger.info("⟦watch-logins⟧ streaming \(episode.id) with its login")
                        } else if resolvedURL == nil {
                            self.logger.info("⟦watch-logins⟧ streaming \(episode.id) without its login: unresolved")
                        } else {
                            self.logger.info("⟦watch-logins⟧ streaming \(episode.id) without its login: refusedByPolicy")
                        }
                    }
                }
                // Every play waits above (the audio session, and the Keychain read for any feed), so a Stop or a newer
                // play may have superseded this one meanwhile, protected or not.
                guard self.playGeneration == generation else {
                    self.logger.info("dropped a play: a newer play or Stop superseded it: \(episode.id)")
                    return
                }
                self.beginPlayback(of: episode, at: streamURL, authHeaders: authHeaders)
            } catch {
                self.playbackSource = .none
                self.statusText = WatchStatusText.connectHeadphones
                self.logger.error("Audio session activation failed: \(error.localizedDescription)")
            }
        }
    }

    /// Player construction after the audio session is active. Main actor.
    /// - Parameter authHeaders: a protected feed's login as `WatchAuthPolicy.streamingHeaders` allowed it for `url`;
    ///   nil for every other stream and for a local file.
    private func beginPlayback(of episode: WatchEpisode, at url: URL, authHeaders: [String: String]?) {
        // `AVPlayerItem(url:)` offers no way to set a User-Agent; constructing
        // the asset explicitly does. A watch download and a phone download of
        // the same episode are two separate requests to the host, so the watch
        // identifies itself as the watch.
        var options: [String: Any] = [AVURLAssetHTTPUserAgentKey: HTTPUserAgent.forURL(url)]
        // Not a declared symbol, so a literal, as in `AudioManager.assetOptions`.
        if let authHeaders { options["AVURLAssetHTTPHeaderFieldsKey"] = authHeaders }
        let asset = AVURLAsset(url: url, options: options)
        let item = AVPlayerItem(asset: asset)
        player = AVPlayer(playerItem: item)
        player?.rate = Float(currentEffectiveSpeed)
        player?.play()
        currentEpisode = episode
        isPlaying = true
        hasSetupAudio = true
        startTimer()
        setupEndOfTrackObserver()

        if episode.position > 0 {
            let targetTime = CMTime(seconds: Double(episode.position), preferredTimescale: 1)
            player?.seek(to: targetTime)
            progress = Double(episode.position)
        }

        statusText = playbackSource == .streaming ? WatchStatusText.streaming : WatchStatusText.playing
        updateNowPlayingInfo()
        setupRemoteCommands()
        logger.info("Playback started: \(episode.title) (\(self.playbackSource == .local ? "local" : "streaming"))")

        WatchComplicationRefresher.update { data in
            data.nowPlayingTitle = episode.title
            data.nowPlayingPodcast = episode.album
            data.isPlaying = true
        }
    }

    // MARK: - Toggle Play/Pause

    func togglePlayPause() {
        performTransport(.toggle)
    }

    /// Every play/pause entry point (PlayerView's button, AirPods, Now Playing) lands here. The decision reads
    /// `isPlaying`, the listener's intent, which stays true through a buffer stall, unless
    /// the player is `.paused` underneath it (a system interruption the watch doesn't observe).
    func performTransport(_ command: WatchTransportDecision.Command) {
        let playing = WatchTransportDecision.effectiveIsPlaying(
            intent: isPlaying, playerIsPaused: player?.timeControlStatus == .paused)
        switch WatchTransportDecision.action(for: command, isPlaying: playing) {
        case .pause: pausePlayback()
        case .resume: resumePlayback()
        case .none: logger.debug("Transport command ignored: already in the requested state")
        }
    }

    /// Resume the loaded episode and restart the 1 Hz timer, which a pause → inactive → active cycle left off.
    private func resumePlayback() {
        guard let p = player else { return }
        p.rate = Float(currentEffectiveSpeed)
        p.play()
        isPlaying = true
        // A pause during a stall leaves the stamp set (timerFired skips both status branches while paused);
        // resuming starts a new stall clock instead of tripping the timeout on the first tick.
        bufferStallStart = nil
        statusText = playbackSource == .streaming ? WatchStatusText.streaming : WatchStatusText.playing
        startTimer()   // refuses to run in the background; the foreground observer restarts it
        updateNowPlayingPlaybackState()

        WatchComplicationRefresher.update { data in
            data.isPlaying = self.isPlaying
        }
    }

    /// Pause playback — timeControlStatus-INDEPENDENT (unconditional: pauses
    /// whatever is currently loaded; never branches on `AVPlayer.timeControlStatus`).
    /// The pause branch of `performTransport(_:)`, and called directly by
    /// `timerFired()`'s sleep-timer expiry.
    ///
    /// During a buffer stall `timeControlStatus` is not `.playing` even though
    /// `isPlaying` is still true. The sleep timer used to route through a toggle
    /// that branched on `timeControlStatus`, so it resumed instead of pausing.
    /// Every manual tap and remote command decides on
    /// `isPlaying` too (`WatchTransportDecision`).
    private func pausePlayback() {
        guard let p = player else { return }
        p.pause()
        isPlaying = false
        statusText = WatchStatusText.paused
        // Durably push the final position to the phone so resume works after a pause.
        let secs = CMTimeGetSeconds(p.currentTime())
        if let episode = currentEpisode, secs.isFinite, secs > 0 {
            sessionManager?.sendProgress(episodeId: episode.id, position: Int(secs))
        }
        updateNowPlayingPlaybackState()

        WatchComplicationRefresher.update { data in
            data.isPlaying = self.isPlaying
        }
    }

    // MARK: - Seek
    
    func seek(by seconds: Double) {
        guard let p = player else { return }
        let current = p.currentTime()
        let newTime = CMTimeAdd(current, CMTimeMakeWithSeconds(seconds, preferredTimescale: 1))
        p.seek(to: newTime)
        // The target, not p.currentTime(): the seek is asynchronous, so reading back now can return the old time.
        let target = CMTimeGetSeconds(newTime)
        if target.isFinite { progress = max(0, target) }
        updateNowPlayingPlaybackState()   // with the wrist down nothing else corrects Now Playing's elapsed time
    }
    
    func seek(to seconds: Double) {
        guard let p = player else { return }
        let targetTime = CMTime(seconds: seconds, preferredTimescale: 1)
        p.seek(to: targetTime)
        if seconds.isFinite { progress = max(0, seconds) }
        updateNowPlayingPlaybackState()
    }
    
    // MARK: - Stop
    
    func stop() {
        // Ends the intent to play: a protected stream still resolving in play(episode:) must not start after a Stop.
        playGeneration &+= 1
        // Capture and push the final position BEFORE teardown, while currentTime() is still valid.
        if let p = player, let episode = currentEpisode {
            let secs = CMTimeGetSeconds(p.currentTime())
            if secs.isFinite, secs > 0 {
                sessionManager?.sendProgress(episodeId: episode.id, position: Int(secs))
            }
        }
        player?.pause()
        player = nil
        stopTimer()
        currentEpisode = nil
        isPlaying = false
        hasSetupAudio = false
        progress = 0
        playbackSource = .none
        statusText = WatchStatusText.noEpisode
        clearNowPlayingInfo()
        
        // Reset freeze-fix tracking state
        remoteCommandsConfigured = false
        lastPublishedProgress = nil
        lastNowPlayingUpdate = nil
        cachedArtwork = nil
        failedArtworkURLs.removeAll()
        bufferStallStart = nil
        artworkFetchTask?.cancel()
        artworkFetchTask = nil
        
        if let observer = endOfTrackObserver {
            NotificationCenter.default.removeObserver(observer)
            endOfTrackObserver = nil
        }

        WatchComplicationRefresher.update { data in
            data.nowPlayingTitle = nil
            data.nowPlayingPodcast = nil
            data.isPlaying = false
        }

        // CAROUSEL FIX: Deactivate audio session when nothing is playing.
        // An active audio session without playback keeps watchOS from suspending
        // the app → eventual watchdog kill.
        deactivateAudioSession()
    }

    /// Deactivate the AVAudioSession when nothing is playing.
    /// This lets watchOS fully suspend the app and prevents watchdog enforcement.
    private func deactivateAudioSession() {
        do {
            try AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
            logger.debug("Audio session deactivated")
        } catch {
            // Log but don't crash — deactivation failure is non-fatal
            logger.debug("Audio session deactivation failed (non-fatal): \(error.localizedDescription)")
        }
    }
    
    // MARK: - Progress Timer
    
    private func startTimer() {
        stopTimer()
        guard !isInBackground else {
            logger.debug("Skipping timer start — app is in background")
            return   // foreground observer restarts it
        }
        // Freeze fix: reduced from 0.5s → 1.0s to cut CPU/UI pressure in half
        timer = Timer.scheduledTimer(withTimeInterval: 1.0, repeats: true) { [weak self] _ in
            self?.timerFired()
        }
    }
    
    private func stopTimer() {
        timer?.invalidate()
        timer = nil
    }
    
    private func timerFired() {
        if let sleepTimer, sleepTimer.isExpired(at: Date()) {
            logger.info("Sleep timer expired — pausing")
            self.sleepTimer = nil
            // Call pausePlayback() directly, NOT togglePlayPause() — during
            // a buffer stall, timeControlStatus != .playing even though isPlaying
            // is true, so togglePlayPause()'s branch would RESUME instead of
            // pause here. pausePlayback() is timeControlStatus-independent.
            if isPlaying { pausePlayback() }   // pauses + pushes position durably
            return
        }

        guard let p = player, let episode = currentEpisode else { return }
        
        let rawProgress = CMTimeGetSeconds(p.currentTime())
        
        // Freeze fix: only publish @Published progress when it changes ≥1s
        // This prevents redundant SwiftUI view re-renders across the entire app
        let shouldPublish: Bool
        if let lastPub = lastPublishedProgress {
            shouldPublish = abs(rawProgress - lastPub) >= 1.0
        } else {
            shouldPublish = true
        }
        
        if shouldPublish {
            progress = rawProgress
            lastPublishedProgress = rawProgress
        }
        
        // Periodic Progress Sync to Phone
        let syncInterval = sessionManager?.positionSyncInterval ?? 30.0
        if Date().timeIntervalSince(lastSyncTime) >= syncInterval {
            sessionManager?.sendProgress(episodeId: episode.id, position: Int(rawProgress))
            lastSyncTime = Date()
            
            // Update local WatchEpisode position for persistence
            if let sm = sessionManager,
               let index = sm.episodes.firstIndex(where: { $0.id == episode.id }) {
                sm.episodes[index].position = Int(rawProgress)
            }
        }
        
        // Status update
        if let error = p.currentItem?.error {
            logger.error("Player item failed: \(error.localizedDescription)")
            let message = WatchStatusText.error(error.localizedDescription)
            bufferStallStart = nil
            stop()                    // releases player, timer, audio session
            statusText = message      // stop() resets statusText — restore the error for the UI
            return
        } else if p.status == .failed {
            logger.error("Player failed")
            bufferStallStart = nil
            stop()
            statusText = WatchStatusText.failed
            return
        } else if p.timeControlStatus == .playing {
            bufferStallStart = nil
            if shouldPublish {
                let mins = Int(rawProgress) / 60
                let secs = Int(rawProgress) % 60
                let elapsed = "\(mins):\(String(format: "%02d", secs))"
                let newStatus = playbackSource == .streaming
                ? WatchStatusText.streamingAt(elapsed)
                : WatchStatusText.playingAt(elapsed)
                // CAROUSEL FIX: Only publish when string actually changes.
                // Avoids redundant @Published writes that invalidate every
                // observing SwiftUI view each second.
                if newStatus != statusText {
                    statusText = newStatus
                }
            }
        } else if p.timeControlStatus == .waitingToPlayAtSpecifiedRate {
            // Buffer stall detection
            if bufferStallStart == nil {
                bufferStallStart = Date()
            } else if let start = bufferStallStart,
                      Date().timeIntervalSince(start) > maxBufferStallSeconds {
                pausePlayback()   // Now Playing rate, complication and the phone's position, like every pause
                statusText = WatchStatusText.stalled
                bufferStallStart = nil
                logger.warning("Buffer stall timeout — stopping playback")
                return
            }
            statusText = WatchStatusText.buffering
        }
        
        // Freeze fix: throttle now-playing info updates to ~5s intervals
        if let lastUpdate = lastNowPlayingUpdate,
           Date().timeIntervalSince(lastUpdate) < 5.0 {
            // Skip this update cycle
        } else {
            updateNowPlayingProgress()
            lastNowPlayingUpdate = Date()
        }
    }
    
    private func updateProgress() {
        if let p = player {
            progress = CMTimeGetSeconds(p.currentTime())
        }
    }
    
    // MARK: - Auto-Advance (End of Track)
    
    private func setupEndOfTrackObserver() {
        // Remove previous observer
        if let observer = endOfTrackObserver {
            NotificationCenter.default.removeObserver(observer)
        }
        
        endOfTrackObserver = NotificationCenter.default.addObserver(
            forName: .AVPlayerItemDidPlayToEndTime,
            object: player?.currentItem,
            queue: .main
        ) { [weak self] _ in
            self?.handleTrackEnd(reason: .finished)
        }
    }

    /// Whether a track ended because it played to completion, or because the
    /// user skipped it. Only `.finished` counts as a real completion — it's
    /// the only case that marks the episode played on the phone.
    enum TrackEndReason { case finished, skipped }

    private func handleTrackEnd(reason: TrackEndReason) {
        guard let ended = currentEpisode else {
            logger.debug("Track end with no current episode — stopping")
            stop()
            return
        }
        logger.info("Track end (\(reason == .finished ? "finished" : "skipped")): \(ended.title)")

        // Snapshot the queue BEFORE any mutation — markAsPlayed removes the
        // episode locally, which would break next-episode selection.
        let queueIds = sessionManager?.episodes.map(\.id) ?? []
        let nextId = WatchAdvancePlanner.next(after: ended.id, inQueue: queueIds)
        let nextEpisode = nextId.flatMap { id in sessionManager?.episodes.first(where: { $0.id == id }) }

        switch reason {
        case .finished:
            // Real completion: durable final position + real mark-played on the phone.
            sessionManager?.sendProgress(episodeId: ended.id, position: ended.duration)
            sessionManager?.markAsPlayed(for: ended.id)
        case .skipped:
            // A skip is NOT a finish — push the actual position only.
            if let p = player {
                let secs = CMTimeGetSeconds(p.currentTime())
                if secs.isFinite, secs > 0 {
                    sessionManager?.sendProgress(episodeId: ended.id, position: Int(secs))
                }
            }
        }

        // Sleep timer: "end of episode" stops here instead of advancing, and a
        // duration timer that lapsed while backgrounded (the 1Hz timer is
        // foreground-only) stops playback at the next track boundary.
        if sleepTimer?.stopsAtTrackEnd == true || (sleepTimer?.isExpired(at: Date()) ?? false) {
            sleepTimer = nil
            logger.info("Sleep timer — stopping at track end")
            stop()
            return
        }

        if let nextEpisode {
            logger.info("Auto-advancing to: \(nextEpisode.title)")
            play(episode: nextEpisode)
        } else {
            logger.info("No next episode — stopping playback")
            stop()
        }
    }
    
    // MARK: - MPNowPlayingInfoCenter (Watch Lock Screen / Dock)
    
    private func updateNowPlayingInfo() {
        guard let episode = currentEpisode else { return }
        
        var info: [String: Any] = [
            MPMediaItemPropertyTitle: episode.title,
            MPMediaItemPropertyArtist: episode.album,
            MPMediaItemPropertyAlbumTitle: episode.album,
            MPNowPlayingInfoPropertyPlaybackRate: player?.rate ?? 1.0,
            MPNowPlayingInfoPropertyDefaultPlaybackRate: Float(1.0),
            MPNowPlayingInfoPropertyElapsedPlaybackTime: progress,
            MPMediaItemPropertyPlaybackDuration: TimeInterval(episode.duration),
        ]
        
        // Freeze fix: reuse artwork already decoded rather than refetching it.
        // It must go into `info` here, not just be skipped — publishing `info`
        // without it is what blanked Now Playing when auto-advance moved to
        // another episode of the same show.
        let plan = WatchNowPlayingArtworkPlan.plan(
            candidates: episode.artworkURLs(), cachedURL: cachedArtwork?.url,
            failedURLs: failedArtworkURLs)
        if plan.useCached, let cachedArtwork {
            info[MPMediaItemPropertyArtwork] = cachedArtwork.artwork
        }

        // CAROUSEL FIX: Cancel previous artwork fetch to prevent unbounded
        // concurrent network Tasks when episodes change rapidly.
        artworkFetchTask?.cancel()
        artworkFetchTask = nil
        if !plan.fetch.isEmpty {
            let episodeId = episode.id
            artworkFetchTask = Task { @MainActor [weak self] in
                // Try each URL in order: the episode's own image can be broken
                // while the podcast's loads fine.
                for url in plan.fetch {
                    guard !Task.isCancelled else { return }
                    // 256px is ample for the watch now-playing artwork slot.
                    let image = await WatchArtworkLoader.load(from: url, maxPixelSize: 256)
                    guard !Task.isCancelled, let self else { return }
                    guard let image else {
                        // Not cancelled, so this URL really failed: don't ask again.
                        self.rememberFailedArtwork(url)
                        continue
                    }
                    guard self.currentEpisode?.id == episodeId else { return }
                    // MediaPlayer calls this handler on its own queue; the block is not NS_SWIFT_SENDABLE.
                    // `@Sendable` keeps the closure from inheriting this Task's main-actor isolation (and
                    // its Swift 6 runtime check). The body only returns the captured image.
                    let artwork = MPMediaItemArtwork(boundsSize: image.size) { @Sendable _ in image }
                    self.cachedArtwork = (url, artwork)
                    // Read-modify-write: elapsed time and rate have moved on
                    // since `info` was built. Nothing published means the
                    // player was stopped meanwhile — don't resurrect it.
                    guard var current = MPNowPlayingInfoCenter.default().nowPlayingInfo else { return }
                    current[MPMediaItemPropertyArtwork] = artwork
                    MPNowPlayingInfoCenter.default().nowPlayingInfo = current
                    return
                }
            }
        }

        MPNowPlayingInfoCenter.default().nowPlayingInfo = info
        lastNowPlayingUpdate = Date()
    }

    private func rememberFailedArtwork(_ url: URL) {
        // Two URLs per episode at most; the bound is against a session that
        // walks a very long queue of dead links.
        if failedArtworkURLs.count >= 64 { failedArtworkURLs.removeAll() }
        failedArtworkURLs.insert(url)
        logger.debug("Artwork failed, not retrying this session: \(url.absoluteString)")
    }

    private func updateNowPlayingProgress() {
        guard var info = MPNowPlayingInfoCenter.default().nowPlayingInfo else { return }
        info[MPNowPlayingInfoPropertyElapsedPlaybackTime] = progress
        info[MPNowPlayingInfoPropertyPlaybackRate] = isPlaying ? (player?.rate ?? 1.0) : 0.0
        MPNowPlayingInfoCenter.default().nowPlayingInfo = info
    }
    
    private func updateNowPlayingPlaybackState() {
        guard var info = MPNowPlayingInfoCenter.default().nowPlayingInfo else { return }
        info[MPNowPlayingInfoPropertyPlaybackRate] = isPlaying ? (player?.rate ?? 1.0) : 0.0
        info[MPNowPlayingInfoPropertyElapsedPlaybackTime] = progress
        MPNowPlayingInfoCenter.default().nowPlayingInfo = info
    }
    
    private func clearNowPlayingInfo() {
        MPNowPlayingInfoCenter.default().nowPlayingInfo = nil
    }
    
    // MARK: - MPRemoteCommandCenter (AirPods, Watch Controls)
    
    private func setupRemoteCommands() {
        let commandCenter = MPRemoteCommandCenter.shared()
        
        // Freeze fix: guard against accumulating targets on every play().
        // removeTarget(nil) clears ALL existing closures before re-adding.
        // Without this, each play() call leaks closures that are never freed,
        // linearly increasing memory usage until watchOS kills the app.
        if remoteCommandsConfigured {
            return  // Already set up — skip to avoid re-registration entirely
        }
        
        // Clear any stale targets from a previous session
        commandCenter.playCommand.removeTarget(nil)
        commandCenter.pauseCommand.removeTarget(nil)
        commandCenter.togglePlayPauseCommand.removeTarget(nil)
        commandCenter.skipBackwardCommand.removeTarget(nil)
        commandCenter.skipForwardCommand.removeTarget(nil)
        commandCenter.nextTrackCommand.removeTarget(nil)
        commandCenter.changePlaybackPositionCommand.removeTarget(nil)
        
        commandCenter.playCommand.isEnabled = true
        commandCenter.playCommand.addTarget { @Sendable [weak self] _ in
            self?.performTransport(.play)
            return .success
        }
        
        commandCenter.pauseCommand.isEnabled = true
        commandCenter.pauseCommand.addTarget { @Sendable [weak self] _ in
            self?.performTransport(.pause)
            return .success
        }
        
        commandCenter.togglePlayPauseCommand.isEnabled = true
        commandCenter.togglePlayPauseCommand.addTarget { @Sendable [weak self] _ in
            self?.performTransport(.toggle)
            return .success
        }
        
        // Skip-interval parity: synced from the iPhone's settings via
        // sessionManager. NOTE accepted limitation — preferredIntervals is only
        // read here, gated by remoteCommandsConfigured above, so a mid-session
        // interval change from the iPhone applies to the remote command targets
        // on next launch, not live. The seek(by:) calls always read the current
        // sessionManager value, so in-app buttons stay live.
        commandCenter.skipBackwardCommand.isEnabled = true
        commandCenter.skipBackwardCommand.preferredIntervals = [NSNumber(value: sessionManager?.skipBackwardSeconds ?? 15)]
        commandCenter.skipBackwardCommand.addTarget { @Sendable [weak self] _ in
            self?.seek(by: -Double(self?.sessionManager?.skipBackwardSeconds ?? 15))
            return .success
        }

        commandCenter.skipForwardCommand.isEnabled = true
        commandCenter.skipForwardCommand.preferredIntervals = [NSNumber(value: sessionManager?.skipForwardSeconds ?? 30)]
        commandCenter.skipForwardCommand.addTarget { @Sendable [weak self] _ in
            self?.seek(by: Double(self?.sessionManager?.skipForwardSeconds ?? 30))
            return .success
        }
        
        commandCenter.nextTrackCommand.isEnabled = true
        commandCenter.nextTrackCommand.addTarget { @Sendable [weak self] _ in
            self?.handleTrackEnd(reason: .skipped)
            return .success
        }
        
        commandCenter.changePlaybackPositionCommand.isEnabled = true
        commandCenter.changePlaybackPositionCommand.addTarget { @Sendable [weak self] event in
            guard let posEvent = event as? MPChangePlaybackPositionCommandEvent else {
                return .commandFailed
            }
            self?.seek(to: posEvent.positionTime)
            return .success
        }
        
        remoteCommandsConfigured = true
    }
}

/// The watch player's status line, from the watch catalog. `statusText` is a `String` drawn by
/// `Text(_: some StringProtocol)`, which never consults the catalog, so every value is localized here.
enum WatchStatusText {
    static var settingUp: String {
        String(localized: "watch.status.settingUp", defaultValue: "Setting up…",
               comment: "Apple Watch player status line while the episode's audio is being prepared. Very short: watch screen.")
    }
    static var batteryLow: String {
        String(localized: "watch.status.batteryLow", defaultValue: "Battery too low to stream",
               comment: "Apple Watch player status line when the watch battery is too low to stream an episode over the network. Very short: watch screen.")
    }
    static var noAudioSource: String {
        String(localized: "watch.status.noAudioSource", defaultValue: "No audio source",
               comment: "Apple Watch player status line when the episode is neither downloaded to the watch nor streamable. Very short: watch screen.")
    }
    static var connectHeadphones: String {
        String(localized: "watch.status.connectHeadphones", defaultValue: "Connect Bluetooth headphones and try again",
               comment: "Apple Watch player status line when playback needs Bluetooth headphones and none are connected. Very short: watch screen. 'Bluetooth' is a name.")
    }
    static var streaming: String {
        String(localized: "watch.status.streaming", defaultValue: "Streaming…",
               comment: "Apple Watch player status line while an episode starts playing over the network rather than from a download. Very short: watch screen.")
    }
    static var playing: String {
        String(localized: "watch.status.playing", defaultValue: "Playing",
               comment: "Apple Watch player status line while a downloaded episode plays. A state, not a command. Very short: watch screen.")
    }
    static var paused: String {
        String(localized: "watch.status.paused", defaultValue: "Paused",
               comment: "Apple Watch player status line while playback is paused. A state, not a command. Very short: watch screen.")
    }
    static var noEpisode: String {
        String(localized: "watch.status.noEpisode", defaultValue: "No episode",
               comment: "Apple Watch player status line when nothing is loaded. Very short: watch screen.")
    }
    static var failed: String {
        String(localized: "watch.status.failed", defaultValue: "Playback failed",
               comment: "Apple Watch player status line when the episode could not be played. Very short: watch screen.")
    }
    static var stalled: String {
        String(localized: "watch.status.stalled", defaultValue: "Stopped: buffering too long",
               comment: "Apple Watch player status line after playback was stopped because the stream kept buffering. Very short: watch screen.")
    }
    static var buffering: String {
        String(localized: "watch.status.buffering", defaultValue: "Buffering…",
               comment: "Apple Watch player status line while the stream is loading more audio. Very short: watch screen.")
    }
    static func error(_ description: String) -> String {
        String(localized: "watch.status.error", defaultValue: "Error: \(description)",
               comment: "Apple Watch player status line when playback failed with a system error. Argument 1 is the system's error description.")
    }
    static func streamingAt(_ elapsed: String) -> String {
        String(localized: "watch.status.streamingAt", defaultValue: "Streaming \(elapsed)",
               comment: "Apple Watch player status line while streaming, with the elapsed time. Argument 1 is the position as minutes:seconds, e.g. 3:07. Very short: watch screen.")
    }
    static func playingAt(_ elapsed: String) -> String {
        String(localized: "watch.status.playingAt", defaultValue: "Playing \(elapsed)",
               comment: "Apple Watch player status line while a downloaded episode plays, with the elapsed time. Argument 1 is the position as minutes:seconds, e.g. 3:07. Very short: watch screen.")
    }
}
