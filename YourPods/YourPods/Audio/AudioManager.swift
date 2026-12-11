import Foundation
import AVFoundation
import MediaPlayer
#if canImport(UIKit)
import UIKit
#endif
#if canImport(AppKit)
import AppKit
#endif
import os
import Combine

/// What the current Now Playing artwork represents.
///
/// Replaces a boolean `isPlaceholder`, which could not express three states:
/// chapter art is not the episode's own art, so the old
/// `loadedUrl != episodeArtworkUrl` test classified it as an upgradeable
/// placeholder and let the next artwork update clobber it.
enum NowPlayingArtworkKind: Equatable {
    case placeholder   // podcast logo or branded fallback — upgradeable
    case episode       // the episode's own art
    case chapter       // art for the chapter currently playing — highest priority
}

/// How a clip row reached `AudioManager.playEpisode`.
enum ClipRowEntry: Equatable, Sendable {
    /// The listener chose the row (a list, CarPlay, a Home quick action, the menu bar).
    case tapped
    /// The queue arrived at the row by itself: Next, or the end of the episode before it.
    case automatic(autoPlay: Bool)
}

/// Central audio engine wrapping AVQueuePlayer for gapless background podcast playback.
/// Manages all audio playback using native iOS APIs.
///
/// Queue model:
///   - `currentItem` = the episode playing right now (or paused)
///   - `queue` = ordered list of **upcoming** episodes (does NOT include currentItem)
///   - When currentItem finishes, the first item in `queue` is popped and becomes currentItem
@Observable
@MainActor
final class AudioManager {
    // MARK: - Public State
    
    /// Local control ownership only: never persisted or used as a sync timestamp.
    private(set) var macPlaybackCommandRevision: UInt64 = 0
    /// Every command the listener gives bumps the revision, before any branch. Internal because `PlayerManager` records the
    /// press or seek that an Ultra run takes: it never reaches the engine, and an automatic resume waiting on this revision
    /// must still see that the listener took control.
    func recordMacPlaybackCommand() { macPlaybackCommandRevision &+= 1 }

    var isPlaying: Bool = false {
        didSet {
            if isPlaying {
                liftRestoredClaimCap()
                adoptedAwaitingListener = nil   // the engine is playing it here, so this device is the live source
            }
            // The edge only: a play or a resume, never a repeat `true` (the rate observer reports every rate change).
            if isPlaying, !oldValue { onPlaybackStarted?() }
            syncTrimSilenceActuator()
        }
    }
    var currentItem: QueueItem? {
        didSet {
            if !isRestoringQueue, oldValue?.id != currentItem?.id || oldValue?.podcastUrl != currentItem?.podcastUrl {
                queueSelectionRevision &+= 1
            }
            // Recovery/adoption can retain a public snapshot across a credential
            // change. Only the existing resolver may promote the same live item
            // from private/unknown to public; preserve its newer session verdict.
            if !isApplyingFeedPrivacy, let previous = oldValue, var incoming = currentItem,
               previous.id == incoming.id, previous.podcastUrl == incoming.podcastUrl,
               previous.isPrivateFeed != false, incoming.isPrivateFeed == false {
                isApplyingFeedPrivacy = true
                incoming.isPrivateFeed = previous.isPrivateFeed
                currentItem = incoming
                isApplyingFeedPrivacy = false
            }
            // This is the synchronous invalidation point for stop, episode
            // switch, auto-advance and privacy reclassification. The service
            // serializes its later OS 27 async clear/update calls.
            nowPlayingRelevance?.setCurrent(currentItem)
            // Only a show change notifies `loadedPodcastUrl`: the 5 s progress timer rewrites `currentItem` with a new
            // position, and what observes the show (the skip-distance tracking) must not run on that tick.
            if currentItem?.podcastUrl != loadedPodcastUrl { loadedPodcastUrl = currentItem?.podcastUrl }
            if oldValue?.id != currentItem?.id || oldValue?.podcastUrl != currentItem?.podcastUrl {
                pendingMediaDonation = nil
            }
            guard !isApplyingFeedPrivacy,
                  oldValue?.id != currentItem?.id || oldValue?.podcastUrl != currentItem?.podcastUrl
                    || oldValue?.authHeaders != currentItem?.authHeaders
                    || (oldValue?.isPrivateFeed != nil && currentItem?.isPrivateFeed == nil) else { return }
            scheduleFeedPrivacyResolution()
        }
    }
    var currentPosition: TimeInterval = 0
    var currentDuration: TimeInterval = 0
    var isBuffering: Bool = false
    var playbackRate: Float = 1.0
    var errorMessage: String?

    /// Wall-clock instant this device's playback state last *changed* (play, seek,
    /// load, stop, or a pause that changes playback; a pause on an idle player
    /// changes nothing and leaves it alone). Used as the client event time for sync:
    /// the server honors the device whose change is newest, so a stale offline
    /// device cannot clobber newer cross-device state. Persisted across launches.
    private(set) var playbackEventTime: Date = .distantPast

    /// The event time to send with a playback push. While actively playing, the
    /// device is the live source of truth, so it reports `now`; while paused/idle it
    /// reports the frozen last-change time so it loses to any newer remote change.
    var playbackEventTimeForSync: Date {
        isPlaying ? now() : playbackEventTime
    }

    /// The instant on the injected playback clock: when a listener's act happened (a stop's tap, an episode switch), for a
    /// push about an episode this launch never observed.
    var clockNow: Date { now() }

    /// Stamp `playbackEventTime` to the current clock. Called from every local playback-state transition
    /// (play, seek, load, stop, and a pause that changes playback: audio playing, meant to play or loading). A pause on
    /// an idle player is not one, and does not call this (`pause()`).
    private func stampPlaybackEvent() {
        playbackEventTime = now()
        playbackObservedThisLaunch = true
        localPlaybackEvents &+= 1
        adoptedAwaitingListener = nil   // the listener acted on the episode here
    }

    /// How many local playback events this launch has seen: it moves exactly when `stampPlaybackEvent()` does, so a
    /// cross-device load that installs another device's event time (`playEpisode(eventTime:)`) or position
    /// (`adoptRemotePosition`) leaves it alone. Tests compare two reads of it to tell the listener's own action from a sync's;
    /// the claim withhold that used to read it is the adopt-only marker now (`adoptedAwaitingListener`).
    private(set) var localPlaybackEvents: UInt64 = 0

    /// Whether anything this launch has actually touched playback: a play, seek, load, stop, remote adopt, or a pause that
    /// changed playback (a pause on an idle player touches nothing). False for an item merely restored into the mini player —
    /// its position is not an observation of this launch, and publishing it as one (with
    /// any stamp) would claim a change nobody made. Never set by init or restore. An adopt sets it, but an adopt alone licenses
    /// no claim (`adoptedAwaitingListener`).
    private(set) var playbackObservedThisLaunch = false

    /// Whether `currentPosition` is a snapshot that nothing this launch has
    /// heard: restored from disk, or loaded from a saved place, and not yet produced by the engine, a seek or an adopt that
    /// carries the instant it was observed. A play is an act on the episode but not an observation of its playhead, so a
    /// claim made before any audio came out names no position.
    @ObservationIgnored private(set) var positionAwaitsObservation = false

    /// Media seconds of normal forward playback of the current episode since
    /// it last STARTED, the "heard" that decides whether Next keeps it in Up Next. Not its saved position: resumed at 40
    /// minutes and heard for 10 seconds is 10. Counted by the engine's ticks (`countHeard`), so a seek, a skip, a chapter or
    /// transcript jump and skip-intro add nothing, and 2x counts double.
    ///
    /// A start resets it: a play of another episode (a tap, Next, auto-advance, an adopt), a tap play of the loaded episode,
    /// and any return of the episode from a clip run, playing or paused (`endSegmentSession`, item 7). A stop leaves nothing to
    /// count. A pause, a seek, a reload of the loaded episode (the cold start, stream recovery) and a relaunch keep it: it is
    /// saved with the current item on the existing persistence cadence, never per tick. A playlist segment neither counts nor
    /// resets it, so a parked episode keeps its count until the session gives it back.
    @ObservationIgnored private(set) var heardSinceStart: TimeInterval = 0
    /// The last engine tick `countHeard` read: its position and the playback-clock instant. Nil until a running tick, and again
    /// after anything that moves the playhead other than playback (a seek, an adopt, a load, a stop, an engine-stopped tick).
    @ObservationIgnored private var heardAnchor: (position: TimeInterval, at: Date)?

    /// The Up Next rows Next LEFT there, by episode id. Next from an unfinished episode
    /// heard for `leftByNextHeardSeconds` or more since it started puts it back at the top of Up Next and marks it here; under
    /// that it is dropped as before. While an episode is loaded, Next and the end of an episode pass marked rows
    /// (`episodeNextWillPlay`), so Next keeps moving down and never bounces back to them, and with only marked rows below, Next
    /// pauses in place. With nothing loaded, the head plays, marked or not.
    ///
    /// A mark goes with its row: when the row leaves Up Next (played by any route, removed, cleared, dropped by a pull) its mark
    /// goes too (`queue`'s didSet). Move to Top and Play Next on a marked row clear its mark: play it next. A stop and a play of
    /// an episode that is not in Up Next (a library pick, a tap of the loaded episode) clear them all, so Next starts from the
    /// top again. Local to this device, never on the wire; saved beside Up Next, so a relaunch keeps them.
    @ObservationIgnored private(set) var leftByNext: Set<String> = [] {
        didSet {
            guard leftByNext != oldValue, !isRestoringQueue, !queuePersistenceReadOnly else { return }
            persistQueue()
        }
    }

    /// How much of an episode, in `heardSinceStart`, Next must have heard to leave it in Up Next.
    static let leftByNextHeardSeconds: TimeInterval = 30

    /// What Next and the end of an episode play: the first Up Next row that is not the loaded episode and, while one is loaded,
    /// not a row Next left there (`leftByNext`). With nothing loaded, the head of Up Next, left or not: Next starts from the top.
    var episodeNextWillPlay: QueueItem? {
        queue.first { $0.id != currentItem?.id && (currentItem == nil || !leftByNext.contains($0.id)) }
    }
    
    /// The iOS twin of the web's restored-claim cap: the episode `restoreQueue` brought back and the stamp it was saved
    /// with, until this launch plays it. A scrub, an adopt, a paused load and a pause each mark it observed this launch, and
    /// none of them is a listen, so none clears it: a Play press for it does, and so does the engine reporting it playing
    /// (`isPlaying`). Matched by identity and never cleared by a switch, so the episode reloaded later keeps it until it plays.
    struct RestoredClaim: Equatable {
        let id: String
        let podcastUrl: String
        let savedStamp: Date
    }
    @ObservationIgnored private(set) var restoredUnplayed: RestoredClaim?

    /// How old a restored episode's saved stamp may be and still claim now-playing before this launch plays it: the web's
    /// restored-claim cap. It caps `nowPlaying: true` claims only. A stop is never aged out.
    static let restoredClaimMaxAge: TimeInterval = 30 * 60

    /// Whether a `nowPlaying: true` claim for `item` is withheld, because it is the restored episode, not played this
    /// launch, and its saved stamp is strictly older than `restoredClaimMaxAge` on the playback clock. Never asked of a stop.
    func withholdsRestoredNowPlayingClaim(for item: QueueItem) -> Bool {
        guard let restored = restoredUnplayed, restored.id == item.id, restored.podcastUrl == item.podcastUrl else { return false }
        return now().timeIntervalSince(restored.savedStamp) > Self.restoredClaimMaxAge
    }

    /// This launch is playing the restored episode, so the restored-claim cap no longer applies to it. Two string compares, no I/O: it
    /// runs on every `isPlaying = true` (the rate observer, `play()`), never from the periodic time observer.
    private func liftRestoredClaimCap() {
        if let restored = restoredUnplayed, currentItem?.id == restored.id, currentItem?.podcastUrl == restored.podcastUrl {
            restoredUnplayed = nil
            logger.info("⟦restored-claim⟧ \(self.currentItem?.title ?? "the restored episode") played this launch — its now-playing claims are no longer capped")
        }
    }

    /// The episode whose latest state on this device came only from another
    /// device's row, until the listener acts on it here. An adopt is not this device's observation of the episode, so while
    /// this names it the episode makes no `nowPlaying: true` claim (`PlayerManager.pushPlaybackWithCAS`), at any age, and, when
    /// it came from a server row, a stop of it ends no claim (`PlayerManager.recordStop`). Set by both adopt primitives: `adoptRemotePosition` while the engine is
    /// not playing (an adopt into a playing player is not adopt-only: this device is the live source), even after the listener
    /// acted earlier this launch (the adopt is then the latest thing that happened to it), and a load that applies the
    /// server's state (`playEpisode(applyingServerState:)`). Released by every local playback event (`stampPlaybackEvent`) and
    /// by the engine reporting audio (`isPlaying`); a pause that changes nothing is not one. A segment session carries it
    /// in its stash. Not persisted: a relaunch restores an unobserved item, which the unobserved-restore rule already keeps quiet.
    struct AdoptedAwaitingListener: Equatable {
        let audioUrl: String
        /// The row came from the server (a reconcile, a CAS adopt, the Server Wins catch-up), not from the Watch's relay of a
        /// listen on it (`adoptWatchRelayedPosition`). Only a server row's echo is withheld from the progress row, and only
    /// a server row's stop is dropped: the Watch has no sync client, so the claim the row holds is this device's own.
        let fromServerRow: Bool
    }
    @ObservationIgnored private(set) var adoptedAwaitingListener: AdoptedAwaitingListener?

    /// Whether `item` was only adopted here and the listener has not acted on it since, so it has no claim to make.
    func claimAwaitsListener(for item: QueueItem) -> Bool { adoptedAwaitingListener?.audioUrl == item.audioUrl }

    /// Whether `item`'s latest state here is a SERVER row this device adopted and has not acted on, so its versionless
    /// progress row would only echo that row and a stop of it has no claim to end. The Watch's relay is not one: its position
    /// still goes out, and so does its stop.
    func serverAdoptAwaitsListener(for item: QueueItem) -> Bool {
        guard let adopted = adoptedAwaitingListener else { return false }
        return adopted.fromServerRow && adopted.audioUrl == item.audioUrl
    }

    /// Canonical playback rates shared across CarPlay, phone UI, and remote commands.
    static let availableRates: [Float] = [0.5, 0.75, 1.0, 1.25, 1.5, 1.75, 2.0, 2.5, 3.0]
    
    /// Upcoming episodes — does NOT include the currently playing item.
    /// Reorder this list to change what plays next.
    private(set) var queue: [QueueItem] = [] {
        didSet {
            // A mark goes with its row (`leftByNext`).
            if !leftByNext.isEmpty {
                let live = leftByNext.intersection(queue.map(\.id))
                if live != leftByNext { leftByNext = live }
            }
            guard !isRestoringQueue else { return }
            guard queueRestorationState == .ready else { queueDirty = true; return }
            // Local-only classification changes no Watch/CarPlay/Pro payload.
            // applyFeedPrivacy persists once and republishes current metadata.
            guard !isApplyingFeedPrivacy else { return }
            // Whatever the credential cache already knows is applied BEFORE the persist below, so an item of a
            // feed we have already read is written once with its verdict, not written unresolved and again.
            // Only the Keychain reads still outstanding are started afterwards.
            let privacyReads = queue != oldValue ? applyKnownFeedPrivacy(persist: false) : nil
            if !isRestoringQueue {
                queueDirty = true
                persistQueue()
            }
            onQueueChanged?()
            if !isSuppressingMembershipChange {
                onQueueMembershipChanged?()
            }
            if let privacyReads { startFeedPrivacyReads(privacyReads) }
        }
    }
    
    /// Captured from already-loaded subscriptions; never fetch the store in metadata updates.
    @ObservationIgnored private var feedPrivacySubscriptions: [String: Bool] = [:]
    @ObservationIgnored private var feedPrivacyBinding: String?
    @ObservationIgnored private var feedPrivacyGeneration: UInt64 = 0
    @ObservationIgnored private var isApplyingFeedPrivacy = false
    @ObservationIgnored private var feedCredentialsObserver: NSObjectProtocol?
    /// A result obtained before a feed's latest credential change must never be installed.
    @ObservationIgnored private var feedCredentialRevisions: [String: UInt64] = [:]
    @ObservationIgnored var nowPlayingRelevance: NowPlayingRelevanceLifecycle?
    /// What the resolver has answered for each feed URL in the current epoch (only `.present` and `.absent`; a
    /// failed read is not an answer). It lets a queue edit resolve an item of a feed we already read without
    /// demoting anything or touching the Keychain. Cleared when the binding changes, when that feed's credentials
    /// change (`KeychainHelper.feedCredentialsDidChange`) and when the resolver itself is replaced.
    @ObservationIgnored private var feedCredentialPresenceCache: [String: FeedCredentialPresence] = [:]
    /// True from the moment Keychain reads are started until their result is applied or superseded.
    @ObservationIgnored private var isResolvingFeedPrivacy = false
    @ObservationIgnored var feedCredentialPresenceResolver: @Sendable (String) async -> FeedCredentialPresence = {
        KeychainHelper.shared.feedCredentialPresence(forPodcastUrl: $0)
    } {
        didSet { feedCredentialPresenceCache.removeAll() }
    }
    @ObservationIgnored private(set) var feedPrivacyTask: Task<Void, Never>?
    /// Test seam: how many times the library has handed over its feed-privacy snapshot.
    @ObservationIgnored private(set) var feedPrivacyRehydrationCount = 0

    private struct PendingMediaDonation {
        let id: String
        let feedURL: String
        let binding: String?
        let playGeneration: UInt64
    }
    @ObservationIgnored private var pendingMediaDonation: PendingMediaDonation?

    /// Only an explicit play creates a request. Restore and credential repair can
    /// fulfill an existing request, but never create a system suggestion.
    private func requestMediaDonation(playGeneration: UInt64) {
        guard let item = currentItem else { return }
        pendingMediaDonation = PendingMediaDonation(id: item.id, feedURL: item.podcastUrl,
                                                    binding: feedPrivacyBinding, playGeneration: playGeneration)
        fulfillPendingMediaDonation()
    }

    private func fulfillPendingMediaDonation() {
        guard let pending = pendingMediaDonation else { return }
        guard pending.playGeneration == playEpisodeGeneration,
              pending.binding == feedPrivacyBinding,
              let item = currentItem, item.id == pending.id, item.podcastUrl == pending.feedURL else {
            pendingMediaDonation = nil
            return
        }
        guard item.isPrivateFeed != nil else { return }
        pendingMediaDonation = nil
        if item.canPublishSystemFeedIdentity { mediaIntentDonor?.donatePlayback(for: item) }
    }

    /// Launch/feed-change repair, keyed by URL even when no local Episode twin exists.
    /// The optional binding and generation reject late results after a profile or feed change.
    ///
    /// Change-driven: the library hands this over at every `loadSubscriptions()`, which runs during every sync. With
    /// the same binding and subscriptions there is nothing to redo, so it returns, unless a verdict is still
    /// unresolved and no read is in flight (a failed Keychain read leaves it unresolved; the next snapshot retries).
    func rehydrateFeedPrivacy(subscriptions: [String: Bool], binding: String) {
        feedPrivacyRehydrationCount += 1
        let unchanged = feedPrivacyBinding == binding && feedPrivacySubscriptions == subscriptions
        if !unchanged {
            pendingMediaDonation = nil
        }
        if feedPrivacyBinding != binding {
            // A new profile cannot retain the old profile's Siri relevance,
            // even when both profiles contain the same episode identity.
            nowPlayingRelevance?.clear()
            feedCredentialPresenceCache.removeAll()
        }
        feedPrivacySubscriptions = subscriptions
        feedPrivacyBinding = binding
        if unchanged {
            let unresolved = ([currentItem].compactMap { $0 } + queue).contains { $0.isPrivateFeed == nil }
            guard unresolved, !isResolvingFeedPrivacy else { return }
        }
        scheduleFeedPrivacyResolution()
    }

    private func observeFeedCredentialChanges() {
        feedCredentialsObserver = NotificationCenter.default.addObserver(
            forName: KeychainHelper.feedCredentialsDidChange, object: nil, queue: .main
        ) { [weak self] notification in
            guard let url = notification.object as? String else { return }
            performOnMainActor { [weak self] in
                guard let self else { return }
                self.feedCredentialRevisions[url, default: 0] &+= 1
                self.feedCredentialPresenceCache[url] = nil
                guard self.currentItem?.podcastUrl == url || self.queue.contains(where: { $0.podcastUrl == url }) else { return }
                self.pendingMediaDonation = nil
                self.scheduleFeedPrivacyResolution()
            }
        }
    }

    /// The Keychain reads one resolution still needs, and what makes their result valid.
    private struct FeedPrivacyReads {
        let generation: UInt64
        let binding: String
        let subscriptions: [String: Bool]
        let urls: Set<String>
    }

    private func scheduleFeedPrivacyResolution() {
        guard let reads = applyKnownFeedPrivacy(persist: true) else { return }
        startFeedPrivacyReads(reads)
    }

    /// The synchronous half of a resolution. Applies every verdict the library flags, the URL and the credential cache
    /// already decide, and returns the feeds still to be read from the Keychain. A verdict only the cache could have
    /// vouched for, and that the cache no longer holds (restored from disk, brought in by a sync or a recovery, or
    /// invalidated by a credential change or a new profile), is dropped to unresolved before any async work; a
    /// verdict the cache vouches for is never touched, so an unrelated queue edit cannot flap it.
    private func applyKnownFeedPrivacy(persist: Bool) -> FeedPrivacyReads? {
        guard let binding = feedPrivacyBinding, !isApplyingFeedPrivacy, !isRestoringQueue else { return nil }
        feedPrivacyGeneration &+= 1
        feedPrivacyTask?.cancel()
        let subscriptions = feedPrivacySubscriptions
        let known = feedCredentialPresenceCache
        applyFeedPrivacy(persist: persist) { item in
            Self.feedPrivacyVerdict(for: item, subscriptions: subscriptions, presence: known[item.podcastUrl])
        }
        let urls = Set(([currentItem].compactMap { $0 } + queue).map(\.podcastUrl).filter { known[$0] == nil })
        return FeedPrivacyReads(generation: feedPrivacyGeneration, binding: binding,
                                subscriptions: subscriptions, urls: urls)
    }

    private func startFeedPrivacyReads(_ reads: FeedPrivacyReads) {
        guard !reads.urls.isEmpty else {
            isResolvingFeedPrivacy = false
            feedPrivacyTask = nil
            // Everything was decided synchronously, so a pending explicit-play donation can proceed now.
            fulfillPendingMediaDonation()
            return
        }
        isResolvingFeedPrivacy = true
        let resolver = feedCredentialPresenceResolver
        let urls = reads.urls
        let worker = Task.detached {
            var presence: [String: FeedCredentialPresence] = [:]
            for url in urls {
                guard !Task.isCancelled else { return presence }
                presence[url] = await resolver(url)
            }
            return presence
        }
        feedPrivacyTask = Task { [weak self] in
            let presence = await withTaskCancellationHandler {
                await worker.value
            } onCancel: { worker.cancel() }
            guard !Task.isCancelled, let self,
                  self.feedPrivacyGeneration == reads.generation, self.feedPrivacyBinding == reads.binding,
                  self.feedPrivacySubscriptions == reads.subscriptions else { return }
            self.isResolvingFeedPrivacy = false
            // Only a definite answer is remembered: a failed read must be retried, not cached.
            for (url, answer) in presence where answer != .unknown { self.feedCredentialPresenceCache[url] = answer }
            let answers = self.feedCredentialPresenceCache.merging(presence) { _, read in read }
            self.applyFeedPrivacy(persist: true) { item in
                Self.feedPrivacyVerdict(for: item, subscriptions: reads.subscriptions, presence: answers[item.podcastUrl])
            }
            self.fulfillPendingMediaDonation()
        }
    }

    /// The classification of one item. `presence` is nil when the Keychain has not been read for its feed in this
    /// epoch, in which case only an already-private verdict survives and anything else is unresolved.
    private static func feedPrivacyVerdict(for item: QueueItem, subscriptions: [String: Bool],
                                           presence: FeedCredentialPresence?) -> Bool? {
        if subscriptions[item.podcastUrl] == true || item.authHeaders?.isEmpty == false
            || FeedURLPrivacy.carriesSecret(item.podcastUrl) { return true }
        switch presence {
        case nil: return item.isPrivateFeed == true ? true : nil
        case .present?: return true
        case .absent?:
            // A durable private item with no surviving subscription has
            // no model evidence overturning its private classification.
            return subscriptions[item.podcastUrl] == nil && item.isPrivateFeed == true ? true : false
        case .unknown?: return nil
        }
    }

    /// Existing local queue repair seam preserves membership and never pushes to Pro. It writes only what changed:
    /// no persist when no verdict moved, and Now Playing is republished only when the CURRENT item's verdict did
    /// (its entity IDs are the only thing in it that depends on the verdict). `persist: false` is for a caller that
    /// is itself in the middle of a queue write and persists right after.
    private func applyFeedPrivacy(persist: Bool, _ classification: (QueueItem) -> Bool?) {
        isApplyingFeedPrivacy = true
        defer { isApplyingFeedPrivacy = false }
        var currentChanged = false
        if var item = currentItem {
            let verdict = classification(item)
            if item.isPrivateFeed != verdict {
                item.isPrivateFeed = verdict
                currentItem = item
                currentChanged = true
            }
        }
        let repaired = queue.map { item in
            var item = item
            item.isPrivateFeed = classification(item)
            return item
        }
        let queueChanged = repaired != queue
        // Assigned directly with the flag up rather than through `replaceQueueWithoutMembershipChange`, so a caller
        // inside `queue`'s own observer keeps its membership-suppression state.
        if queueChanged { queue = repaired }
        guard currentChanged || queueChanged else { return }
        if persist { persistQueue() }
        if currentChanged, let item = currentItem { updateNowPlayingInfo(for: item) }
    }

    // MARK: - Private
    
    private let logger = Logger(subsystem: "com.yourpods", category: "AudioManager")
    /// `var`, not `let`: a `mediaserverd` restart orphans this instance, and the
    /// only remedy Apple offers is to throw it away and build a new one.
    private var player = AVQueuePlayer()
    private let urlResolver: any EpisodeURLResolving

    /// How the audio session gets activated.
    ///
    /// Injected rather than called inline so activation runs off the main actor —
    /// `setActive(_:)` is slow enough that iOS logs a hang-risk warning when it is
    /// called on the main thread, and the `init` call site is on the launch
    /// critical path. An `init` parameter, not a settable property: the first
    /// activation happens *during* `init`, so a property a test assigns afterwards
    /// would already have missed it.
    private let sessionActivator: any AudioSessionActivating

    private var timeObserver: Any?
    private var itemObservers: [NSKeyValueObservation] = []
    private var cancellables = Set<AnyCancellable>()
    /// Held apart from `cancellables` because the reset handler tears that set
    /// down — an observer stored there would cancel itself mid-delivery and the
    /// app would be blind to every reset after the first.
    private var mediaServicesResetCancellable: AnyCancellable?
    
    // Recovery state
    private var recoveryAttempts = 0

    /// How many times the engine has been asked to start (`startPlayerAtCurrentRate()`).
    ///
    /// Exists because "was the engine re-kicked after the audio session finally
    /// became active" has no other observable. Measured, not assumed: with no item
    /// loaded `player.rate` reads 1.0 — `play()` sets it optimistically and iOS
    /// only forces it back to 0 asynchronously — so it reads "running" at exactly
    /// the moment a re-kick is needed. `isPlaying` is a lagging KVO mirror of that
    /// same rate. The count is the only signal that separates a re-kick from its
    /// absence, which is why the guard in `play()` tests intent instead.
    private var engineStartCount = 0
    private var isRecovering = false
    /// Hard rule: cap retries, then stop the engine. Internal (like
    /// `recoveryBackoffSchedule`) so the cap test asserts against the real value
    /// instead of a copy that can drift.
    static let maxRecoveryAttempts = 5
    /// Escalating backoff delays for stream recovery: 5s, 10s, 15s, 20s, 30s.
    /// Faster than exponential for early retries, with a 30s cap for persistent failures.
    static let recoveryBackoffSchedule: [TimeInterval] = [5, 10, 15, 20, 30]

    /// Content position at which the current outage's most recent failure was seen,
    /// for the per-outage budget rule below. `nil` = no failure on this episode yet.
    private var lastFailurePosition: TimeInterval?

    /// The last position the **player's own clock** reported *while the engine was
    /// running*, i.e. audio that demonstrably came out of it. `nil` = nothing has
    /// played on this item.
    ///
    /// Deliberately NOT `currentPosition`, even though the periodic time observer
    /// writes both. `currentPosition` is the *displayed* position and has other
    /// writers by design — `playEpisode` seeds it from the queue item, and
    /// `adoptRemotePosition` writes another device's position into it (an adopt
    /// that only seeks is invisible, because `AVPlayer.seek` no-ops
    /// with no item loaded). Keying the per-outage retry credit on `currentPosition`
    /// therefore let a *sync pull* re-earn the retry budget: this device burning
    /// retries at 300s, a pull adopting another device's 900s, and the next failure
    /// reading a 600s "jump" that no audio ever produced. `observedPlaybackPosition`
    /// has exactly one writer (`recordObservedPlaybackTime`, called only from the
    /// time observer, which is gated on `.readyToPlay` and on the item `playEpisode`
    /// loaded for `currentItem`), which is what makes "real progress is
    /// the one signal a broken stream cannot fake" true of the field as well as the
    /// rule.
    ///
    /// The observer's `.readyToPlay` gate alone was not enough to make that true:
    /// an item that HAS reached `.readyToPlay` keeps ticking, and `adoptRemotePosition`
    /// issues a real `player.seek` — so the tick right after an adopt reported the
    /// adopted position and wrote it here, laundering it into "played audio". The
    /// two conditions in `recordObservedPlaybackTime` are what close that.
    private var observedPlaybackPosition: TimeInterval?

    /// How far the player's clock may move between two observations and still be
    /// playback rather than a jump. Ticks arrive every 0.5s, so even at 3× speed
    /// with a dropped tick or two the real distance stays well under this; an
    /// adopt, a scrub or a chapter skip is minutes.
    ///
    /// A jump is not played audio, so it must not count toward the per-outage
    /// credit — but it also cannot simply be discarded, or the mark and the clock
    /// would sit on different timelines forever and every later tick would look
    /// like a 600s advance. The mark moves with the jump instead: progress earned
    /// before it is kept, and the jump itself earns nothing.
    static let maxObservedTickJumpSeconds: TimeInterval = 5

    /// How much audio must actually play past a failure before the NEXT failure
    /// counts as a fresh outage with a fresh retry budget.
    ///
    /// Deliberately a distance of played content and not `.readyToPlay`, a first
    /// non-zero rate, or "the recovery returned without error": a URL that loads,
    /// plays half a second and dies satisfies every one of those on every attempt,
    /// which is how the cap became unenforceable in the first place. Real progress
    /// is the one signal a broken stream cannot fake.
    static let newOutageMarginSeconds: TimeInterval = 30

    /// Whether the user currently wants audio, as opposed to whether the engine
    /// happens to be producing it.
    ///
    /// `isPlaying` cannot answer this: it is a KVO mirror of `player.rate`
    /// ("Observe rate (playing/paused)"), so it drops to `false` on its own the
    /// instant a stream stalls — indistinguishable from the user pausing. Stream
    /// recovery must tell those apart, or a dropped stream reloads the episode
    /// paused and recovery silently stops resuming audio.
    ///
    /// Only explicit intent moves this: `play`, `pause`, `stop`, and
    /// `playEpisode`'s `autoPlay`.
    private var wantsPlayback = false

    /// Read-only view of `wantsPlayback`: the player means to play, even while a stall or
    /// stream recovery holds `isPlaying` false. A sync clear of the loaded episode must
    /// treat this as busy — clearing there stops audio the user is waiting on.
    var intendsPlayback: Bool { wantsPlayback }

    /// Identifies the most recent `playEpisode` call. Bumped on entry; every
    /// resumption point in `playEpisode` bails if it no longer matches.
    ///
    /// `playEpisode` claims `currentItem` synchronously but does not touch the
    /// engine until after `await urlResolver.resolveUrl` (up to a 5s HEAD) and
    /// again after `await player.seek`. Without this token, a call parked in that
    /// window resumes into a world where the user has since started a *different*
    /// episode — and tears it out: `player.removeAllItems()`, insert its own item,
    /// seek, `play()`. The user taps one episode and hears another, with the
    /// now-playing UI (which shows the last `currentItem` assignment) disagreeing
    /// with the audio. The parked call is most often a stream-recovery retry, whose
    /// backoff is measured in tens of seconds — exactly when the user gives up
    /// waiting and taps something else. It is also, more mundanely, any two taps close
    /// enough together that the first is still resolving — a streamed episode sits in the
    /// resolver's HEAD while a *downloaded* one skips resolution entirely, so the episode
    /// started second routinely finishes first.
    ///
    /// The disagreement is silent, which is what makes it expensive: everything downstream
    /// — the mini player, the 5-second progress write, the now-playing push — trusts
    /// `currentItem` alone, so one episode's audio plays while another episode's record
    /// collects the position.
    ///
    /// Each call claims a generation and drops itself after a suspension if a newer load
    /// has claimed one since. Newest wins, because the newest is the most recent intent.
    private var playEpisodeGeneration: UInt64 = 0
    @ObservationIgnored private var listenerSelection: (generation: UInt64, cancel: (@MainActor () -> Void)?, loadGeneration: UInt64?)?

    /// The `AVPlayerItem` that `playEpisode` inserted for the load it currently owns, i.e. the
    /// item whose clock and failures describe `currentItem`. `nil` from the moment a load
    /// claims the player until it inserts its own item.
    ///
    /// `playEpisode` assigns `currentItem` (and its position, duration, clip and outro) before
    /// its first suspension, but leaves the OUTGOING item in the player until it has resolved
    /// the incoming URL, up to several seconds later. In that window the outgoing item keeps
    /// ticking `handlePlayerTick` and can still report a failure, and everything it says is
    /// about the previous episode while every field it would be compared against already
    /// belongs to the next one: A's 41:07 judged against B's clip end or outro mark, written
    /// into B's resume position, or a failure of A scheduling a retry of B at A's playhead.
    /// An event is attributed to `currentItem` only when it comes from this item.
    ///
    /// Held weakly: the player keeps the item alive for exactly as long as it can still emit.
    @ObservationIgnored private weak var activePlayerItem: AVPlayerItem?

    /// Whether `handlePlaybackCompleted` has already been given the end of the item this load inserted. One end can
    /// arrive twice, in either order: through the `currentItem → nil` fallback and through
    /// `AVPlayerItemDidPlayToEndTime`. The second would act on whatever the first left: after a clip that ends with
    /// its episode it would complete the episode, and after a playlist hand-off it would pause the finished moment.
    /// Both observers read it. A flag for the load, not a reference to the item: the engine releases a dropped item,
    /// and a weak reference would then read as "nothing handled". Cleared by the next tick the engine produces (an
    /// item played to its end again still ends) and by the next load's insert.
    @ObservationIgnored private var endOfActiveItemHandled = false

    private func isActivePlayerItem(_ item: AVPlayerItem?) -> Bool {
        guard let item else { return false }
        return item === activePlayerItem
    }

    #if os(macOS)
    // The AppKit panel uses Swift Observation, while the engine item and its status publish through KVO.
    private var macSeekReadinessRevision: UInt64 = 0

    /// A retained now-playing snapshot can have a duration without a ready item in the engine.
    var hasLiveSeekableItem: Bool {
        _ = macSeekReadinessRevision
        guard !isInEpisodeTransition, let item = player.currentItem else { return false }
        return isActivePlayerItem(item) && item.status == .readyToPlay
    }
    #endif

    /// The Up Next entry that the load in flight took out of the queue when it adopted its
    /// episode, until that load settles. `nil` when nothing is in flight, and for an episode
    /// that was never in Up Next (played from a list or search).
    ///
    /// Up Next is upcoming-only: from the moment `playEpisode` makes an episode `currentItem`
    /// it is no longer upcoming, and everything that serializes the queue (the Pro push, CarPlay,
    /// the Watch, the widget, a relaunch) relies on that. If the load is then abandoned by
    /// `stop()`, or replaced by a newer load of another episode while it is still in flight, the
    /// listener never heard the episode, so the entry goes back at the head (`stop()`, or the
    /// replacing `playEpisode` unless its `preserveCurrent` already re-queues it). A pause leaves
    /// the episode current and out of Up Next, a skip drops it as skipping any episode does, and
    /// a load that completes settles it.
    @ObservationIgnored private var queueEntryHeldByLoad: QueueItem?

    /// The in-flight stream-recovery retry, if any. Held so that user intent
    /// which supersedes the retry — starting another episode, pausing,
    /// stopping — can cancel it. An unheld retry wakes after its backoff and
    /// force-starts failure-time state on top of whatever is playing now.
    @ObservationIgnored private var recoveryTask: Task<Void, Never>?

    /// The wait between a stream failure and its retry. Injectable so tests can
    /// drive the retry body deterministically instead of sleeping out a real
    /// 5–30s backoff. Zero returns immediately, which lets the local-download
    /// path share the same staleness-checked retry body at no cost.
    @ObservationIgnored var recoveryBackoff: @MainActor (TimeInterval) async -> Void = { seconds in
        guard seconds > 0 else { return }
        try? await Task.sleep(for: .seconds(seconds))
    }

    /// Network monitor for network-aware recovery decisions.
    /// When set, recovery skips retries when offline and auto-retries on connectivity restoration.
    /// Call `subscribeToConnectivityRestoration()` after setting this property.
    @ObservationIgnored var networkMonitor: (any NetworkMonitoring)?
    
    // Auto-advance guard
    var isAdvancingQueue = false
    private var advancingQueueOwner: UInt64?
    
    /// True while a new episode is being loaded (URL resolution → seek → play)
    /// or while auto-advancing between episodes. External code (e.g., syncProgress)
    /// should avoid syncing progress during this window to prevent stale data leaks.
    var isInEpisodeTransition: Bool { isLoadingNewEpisode || isAdvancingQueue }
    
    // Interruption handling (Siri, phone calls, etc.)
    private(set) var wasPlayingBeforeInterruption = false
    
    // Guard: prevent persistQueue() during restoreQueue()
    private var isRestoringQueue = false
    
    /// Dirty flag: true when the queue has been mutated since the last persist.
    /// The 30-second persistence timer skips writes when this is false AND the
    /// player is idle, saving ~26 MB of disk writes over 22 hours.
    private var queueDirty = false
    
    // Timer for periodic progress persistence (safety net)
    private var persistenceTimer: Timer?
    
    // Prevents false completion when swapping episodes. Read by `PlayerManager`'s stop: a load in flight was never heard.
    private(set) var isLoadingNewEpisode = false

    /// Which `playEpisode` call raised `isLoadingNewEpisode`, as a
    /// `playEpisodeGeneration` stamp. A load that finds itself superseded at a
    /// suspension point must clear the flag only when it is still the one standing
    /// behind it: a newer load that has already claimed the flag is *still loading*,
    /// and clearing it there re-opens the end-of-item guard
    /// (`AVPlayerItemDidPlayToEndTime` → `handlePlaybackCompleted`, i.e. a false
    /// completion) and `isInEpisodeTransition` for the rest of the newer load.
    private var isLoadingNewEpisodeOwner: UInt64?

    /// Set by `startPlayerAtCurrentRate()` when a non-1.0 playback rate was
    /// requested but the new AVPlayerItem wasn't `.readyToPlay` yet. Setting
    /// `player.rate` directly on an unready item is silently dropped by
    /// AVQueuePlayer (the auto-advance "silent stop" bug). The `\.status`
    /// observer applies this on `.readyToPlay`, then clears it. Cleared on
    /// `pause()`/`stop()` so a deferred rate can't kick playback after the
    /// user paused or a new load began.
    private var pendingPlaybackRate: Float?

    /// Monotonic token identifying the most recent now-playing metadata update.
    /// Each async artwork load captures the token at start and only applies its
    /// result if it is still the newest — drops stale older-episode images that
    /// would otherwise win the race and leave the wrong artwork on the lock
    /// screen / Dynamic Island.
    private var nowPlayingLoadToken = 0

    private struct ArtworkResolutionKey: Equatable {
        let itemID: String
        let candidates: [String]
    }

    private var artworkResolutionKey: ArtworkResolutionKey?
    private var artworkResolutionRunID: UUID?
    private var artworkResolutionEpisodeURL: String?
    private var artworkResolutionTask: Task<Void, Never>?

    private func cancelArtworkResolution() {
        artworkResolutionTask?.cancel()
        artworkResolutionTask = nil
        artworkResolutionKey = nil
        artworkResolutionRunID = nil
        artworkResolutionEpisodeURL = nil
    }

    /// Episode id whose artwork is currently applied to MPNowPlayingInfoCenter.
    /// Lets us skip redundant image loads and drop the previous episode's
    /// artwork the moment the episode changes.
    private var currentArtworkItemId: String?

    /// What kind of artwork is currently applied to MPNowPlayingInfoCenter —
    /// a placeholder should still be replaced by a later, higher-priority
    /// update (episode or chapter art).
    private(set) var currentArtworkKind: NowPlayingArtworkKind = .placeholder

    /// Chapter index whose artwork is currently displayed, or nil when no
    /// chapter art is showing. Episode-scoped: cleared wherever artwork
    /// state resets (episode change, stop). NOT used as a staleness ratchet
    /// (see `applyChapterArtwork`) — a lower index legitimately arrives on a
    /// backward seek and must still be honored.
    private(set) var currentArtworkChapterIndex: Int?

    // Skip intro/outro
    var skipIntroSeconds: Int = 0
    var skipOutroSeconds: Int = 0

    // MARK: Clip bound

    /// The clip the listener is playing, if any — see `ClipPlaybackState`.
    private(set) var clipState: ClipPlaybackState = .none

    /// Called once when a clip reaches its end and the player pauses there. PlayerManager
    /// runs its own pause bookkeeping from this (position push, stats segment, widgets),
    /// because the pause started here rather than in `PlayerManager.pause()`.
    @ObservationIgnored var onClipEnded: ((QueueItem) -> Void)?

    /// What the engine did by itself that its owner keeps the books on: an interruption began or resumed by itself, one
    /// ended with the player still paused, the output route disappeared, stream recovery gave up, or Next found nothing below
    /// in Up Next and paused the unfinished episode in place (`endNextWithNothingBelow`). Raised after the engine acted, so
    /// `currentPosition` and the playback clock already describe the pause.
    enum EngineTransportEvent: Equatable {
        case interruptionBegan, interruptionResumed, interruptionEndedPaused, routeLost, recoveryExhausted, nextFoundNothingBelow
    }

    /// See `EngineTransportEvent`. `PlayerManager` runs its pause bookkeeping from it (position push, now-playing, stats,
    /// widget), because these pauses start here rather than in `PlayerManager.pause()`.
    @ObservationIgnored var onEngineTransportEvent: ((EngineTransportEvent) -> Void)?

    /// Next has just left this episode at the top of Up Next (`leftByNext`), after the local
    /// move. `PlayerManager` re-adds it on the server as a parked return is re-added (`requeueUnlessFinished`: read first).
    @ObservationIgnored var onEpisodeLeftByNext: ((QueueItem) -> Void)?

    // MARK: Segments

    /// The segment driver's view of a moment: end reached, next/previous asked for,
    /// paused/resumed, session over. Raised only for segments.
    @ObservationIgnored var onSegmentEvent: ((SegmentPlaybackEvent) -> Void)?

    /// Asked first by every Play that reaches the engine while a segment is current (`play()`, and `resumePlayback()` which
    /// cold-starts without it): true means the segment's driver took the press, and nothing else happens, no intent, no
    /// load, no session claim. `PlayerManager` answers it with the Ultra run player. Every surface that does not go through
    /// `PlayerManager.play()` (the CarPlay row, the watch, the Live Activity, the widget, Siri, the media-intent fallback)
    /// ends in one of those two calls, so this is the one place the run sees all of them: a Play during a topic's jump must do
    /// nothing extra, and one on a run held at the jump must reload the part at its start rather than bootstrap the engine.
    @ObservationIgnored var segmentPlayInterceptor: (() -> Bool)?

    /// Asked by the interruption and route-change handlers next to `wantsPlayback`: true means the segment's driver means to be
    /// playing even though the engine's own intent is off. `PlayerManager` answers it with the Ultra run player's jump. During a
    /// topic's jump the engine is paused on purpose (the chime and the announcement play over it) and the run's intent to play
    /// lives only in the run, so a call or an unplugged headphone would otherwise find nothing to pause, and the jump's last step
    /// would start the next part under the call, or on the speaker.
    @ObservationIgnored var segmentDriverIntendsPlayback: (() -> Bool)?

    /// The player means to be playing: the engine's own intent, or the segment driver's during a jump. What an interruption and
    /// a route change decide on; it has no side effect.
    private var playbackIsIntended: Bool {
        wantsPlayback || segmentDriverIntendsPlayback?() == true
    }

    /// Builds the sound source for one topic jump cue (`playCue()`): an `AVAudioPlayer` over the bundled
    /// chime, or nil when the chime is absent or unreadable. Injectable so tests never touch a real player.
    @ObservationIgnored var makeCueBackend: () -> (any UltraCueBackend)? = {
        guard let url = UltraChime.bundledURL else { return nil }
        return UltraAVCueBackend(url: url)
    }

    /// The cue playing now, and the one `playCue()` suspended on it. Both are set together and cleared
    /// together by `resumeCue()`, which resumes the continuation exactly once.
    @ObservationIgnored private var cueBackend: (any UltraCueBackend)?
    @ObservationIgnored private var cueContinuation: CheckedContinuation<Void, Never>?

    /// The listener's own episode, set aside while a segment session is open.
    struct SegmentSessionStash: Equatable {
        let item: QueueItem?
        let position: TimeInterval
        /// The playback clock as it stood once the session had set the episode aside (after the session's own pause, which is a
        /// real change to an episode that was playing): every part's load, play and pause stamps it and marks the launch as having
        /// observed playback, and a run writes nothing about the listener's episode, so the session's end puts both back.
        let playbackEventTime: Date
        let playbackObservedThisLaunch: Bool
        /// Whether the parked episode's playhead was still a snapshot nobody had heard (`positionAwaitsObservation`): the
        /// parts' loads and ticks move that flag too.
        let positionAwaitsObservation: Bool
        /// Whether the parked episode was only adopted here (`adoptedAwaitingListener`): every part's stamp releases it.
        let adoptedAwaitingListener: AdoptedAwaitingListener?
        /// What a tapped clip run's hand-over owes the parked episode: decided here, when it is set aside,
        /// because the completion rule's inputs and the one-completion-per-transition marker are still the episode's now.
        let parkedCompletion: UltraParkedCompletion
    }

    /// Non-nil while a segment session owns the engine.
    private(set) var segmentSession: SegmentSessionStash?

    var isInSegmentSession: Bool { segmentSession != nil }

    /// Open a segment session: set the listener's own episode aside, paused, at the
    /// position it was at. Local only — nothing is pushed for it (a segment session must
    /// not write `/playback/sync`, and pausing through `PlayerManager` would).
    ///
    /// Idempotent: a second session begun inside a session keeps the first stash.
    ///
    /// - Parameter parkingCurrent: `false` for the automatic entry of an Up Next clip row: the listener's episode is
    ///   not set aside but handed over, through the two leave hooks a switch to another episode runs, so Next onto a clip row
    ///   writes exactly what Next onto an episode writes. The session opens with nothing parked.
    func beginSegmentSession(parkingCurrent: Bool = true) {
        guard segmentSession == nil else { return }
        var stashed: QueueItem?
        var position: TimeInterval = 0
        var parkedCompletion: UltraParkedCompletion = .notReached
        if parkingCurrent {
            if var item = currentItem, !item.isPlaylistSegment {
                position = currentPosition.isFinite ? currentPosition : TimeInterval(item.positionSeconds)
                item.positionSeconds = Int(position)
                stashed = item
                // Decided now, the only moment the rule's inputs and the one-completion-per-transition
                // marker are still this episode's (every part load clears the marker). A clip covering the episode says where
                // the clip stopped, not how much was heard. Nothing is completed here: the hand-over to an episode acts on it.
                let pastPoint = !clipState.covers(item.id) && EpisodeCompletionRule.leavingImpliesCompletion(
                    positionSeconds: position, durationSeconds: currentDuration,
                    skipOutroSeconds: skipOutroSeconds, completionRemainingSeconds: completionRemainingSeconds)
                parkedCompletion = !pastPoint ? .notReached : (completionAlreadyReported(for: item.id) ? .alreadyReported : .due)
            }
        } else if let outgoing = currentItem, !outgoing.isPlaylistSegment {
            onItemWillChange?(outgoing)
            completeIfLeavingImpliesIt(outgoing)
        }
        // Silence the episode now: the first moment's load may park in URL resolution.
        if wantsPlayback || isPlaying { pause() }
        segmentSession = SegmentSessionStash(item: stashed, position: position,
                                             playbackEventTime: playbackEventTime,
                                             playbackObservedThisLaunch: playbackObservedThisLaunch,
                                             positionAwaitsObservation: positionAwaitsObservation,
                                             adoptedAwaitingListener: adoptedAwaitingListener,
                                             parkedCompletion: parkedCompletion)
        logger.info("⟦PLAYLIST⟧ session began — set aside \(stashed?.title ?? "nothing") at \(Int(position))s")
    }

    /// Close the segment session and put the listener's episode back exactly where it
    /// was: paused, and NOT loaded — the next play cold-starts it, like a relaunch does.
    /// Deliberately raises no `onItemChanged`, which would push a now-playing write.
    ///
    /// - Parameter restoringParked: `false` ends the session with an empty player whatever was parked (a session opened with
    ///   `parkingCurrent: false` parked nothing, and the episode it handed over is not coming back). The clock stamps and
    ///   the queue persistence are the same.
    func endSegmentSession(restoringParked: Bool = true) {
        recordMacPlaybackCommand()
        guard let stash = segmentSession else { return }
        segmentSession = nil
        // Any moment still loading must bow out rather than start audio after this.
        invalidatePendingEpisodeWork()
        cancelPendingRecovery(reason: "the playlist session ended")
        pendingPlaybackRate = nil
        wantsPlayback = false
        player.pause()
        player.removeAllItems()
        isPlaying = false
        isBuffering = false
        errorMessage = nil
        clearClip(reason: "the playlist session ended")
        observedPlaybackPosition = nil
        lastFailurePosition = nil
        completionFiredItemId = nil
        if restoringParked, let item = stash.item {
            currentItem = item
            currentPosition = stash.position
            currentDuration = TimeInterval(item.durationSeconds ?? 0)
            updateNowPlayingInfo(for: item)
            adoptedAwaitingListener = stash.adoptedAwaitingListener
        } else {
            currentItem = nil
            currentPosition = 0
            currentDuration = 0
            clearNowPlayingInfo()
            adoptedAwaitingListener = nil
        }
        // The parts' loads, plays and pauses stamped the clock; none of that is the listener's episode's. Back before the queue
        // persists, which writes the stamp.
        playbackEventTime = stash.playbackEventTime
        playbackObservedThisLaunch = stash.playbackObservedThisLaunch
        positionAwaitsObservation = stash.positionAwaitsObservation
        // The parked episode's return, playing or paused, is a start; an empty end leaves nothing heard.
        heardSinceStart = 0
        heardAnchor = nil
        persistQueue()
        if restoringParked {
            logger.info("⟦PLAYLIST⟧ session ended — restored \(stash.item?.title ?? "an empty player") at \(Int(stash.position))s")
        } else {
            logger.info("⟦PLAYLIST⟧ session ended — dropped \(stash.item?.title ?? "nothing parked"), not restored; the player is empty")
        }
    }

    /// The listener's episode, or the moment playing when there is no session — what
    /// persistence and a relaunch should see.
    private var persistableCurrentItem: (item: QueueItem?, position: TimeInterval) {
        if let stash = segmentSession { return (stash.item, stash.position) }
        if let item = currentItem, item.isPlaylistSegment { return (nil, 0) }
        return (currentItem, currentPosition)
    }

    /// Why the queue is advancing — decides whether the outgoing episode counts as finished.
    ///
    /// Replaces a `completingCurrent: Bool`, which could only say yes or no and therefore
    /// could not say *"I don't know, look at where they were"*. That gap is the whole defect:
    /// the boolean was set to `false` at the manual sites to stop a skip at twelve minutes
    /// being recorded as a finish, and in doing so it also stopped a skip at fifty-eight
    /// minutes being recorded as one.
    enum AdvanceIntent {
        /// The episode ran out: auto-advance, explicit mark-as-played. The caller *knows*,
        /// so the rule is not consulted and the position is irrelevant.
        case finished
        /// The user moved on: next button, Siri, headphones, car, lock screen. Nothing in
        /// the gesture says whether they finished, so the position is the only evidence.
        case byPosition
        /// Skip Outro reached the outro mark. It completes exactly like `.finished`, and
        /// is its own case because it is the other natural completion: Archive on Complete
        /// hides the episode for it (and for the item running out), and for no other route.
        case skippedOutro
    }

    /// The global "how near the end counts as finished" setting, read fresh on every use.
    ///
    /// A closure for the reason `settingsResolver` above is one: `AudioManager` has no
    /// `SettingsManager` dependency by design, and the value can change mid-episode. The
    /// alternative — a stored `Int` written wherever `skipOutroSeconds` is written — has
    /// three write sites, and missing one would silently revert this to the default for
    /// whichever path was missed.
    ///
    /// Unset answers `EpisodeCompletionRule.defaultCompletionRemainingSeconds`, never `0`:
    /// `0` switches the clause off, which is a user's choice to make and not a fallback's.
    @ObservationIgnored var completionRemainingProvider: (() -> Int)?

    var completionRemainingSeconds: Int {
        completionRemainingProvider?() ?? EpisodeCompletionRule.defaultCompletionRemainingSeconds
    }
    
    /// Callback to re-resolve per-podcast settings at play time.
    /// Returns (skipIntro, skipOutro, playbackSpeed, skipForward, skipBackward).
    /// Set by PlayerManager so AudioManager can query current settings
    /// without a direct SettingsManager dependency.
    @ObservationIgnored var settingsResolver: ((QueueItem) -> (skipIntro: Int, skipOutro: Int, speed: Float, skipForward: Int, skipBackward: Int))?

    /// How far a manual skip moves for the loaded episode: its show's own distances, else the globals.
    /// Every surface reads this, never `SettingsManager`'s globals, and
    /// `updateRemoteCommandIntervals(forward:backward:)` is its only writer: `playEpisode` through `settingsResolver`, and
    /// `PlayerManager`'s tracking whenever the show, its setting or a global changes mid-episode.
    ///
    /// Seeded once from the stored globals, so the lock screen and AirPods use the listener's distances before anything plays.
    private(set) var skipIntervals = SkipIntervals(
        forward: UserDefaults.standard.object(forKey: "skipForwardSeconds") as? Int ?? SkipIntervals.fallback.forward,
        backward: UserDefaults.standard.object(forKey: "skipBackwardSeconds") as? Int ?? SkipIntervals.fallback.backward)

    /// Called after `skipIntervals` changes, never for an unchanged pair: the app points it at the widget, the Live Activity
    /// and the Watch, which cannot observe this object themselves and must not reload for nothing.
    @ObservationIgnored var onSkipIntervalsChanged: ((SkipIntervals) -> Void)?

    /// The feed URL of the loaded episode's show. Written by `currentItem`'s `didSet` only when it actually changes, so an
    /// observer of the show is not woken by the position rewrites `currentItem` gets during playback.
    private(set) var loadedPodcastUrl: String?

    /// Live lookup for a protected feed's `Authorization` header, keyed by the
    /// podcast's feed URL. Defaults to the Keychain so playback is authenticated
    /// without any extra wiring; tests override it so they never touch the real
    /// Keychain. Used by `playEpisode` only when the item's enqueue-time
    /// snapshot is missing (`QueueItem.authHeaders` is excluded from `Codable`,
    /// so every restored / sync-rebuilt item arrives with nil headers).
    @ObservationIgnored var authHeaderResolver: @Sendable (String) async -> String? = { podcastUrl in
        await KeychainHelper.resolvePlaybackAuthHeader(forPodcastUrl: podcastUrl)
    }

    /// Test seam, like `authHeaderResolver` and `assetFactory`: the unauthenticated probe for an episode whose
    /// audio is not on its feed's host.
    @ObservationIgnored var loginProbe: @Sendable (String) async -> StreamLoginPolicy.ProbeResult =
        { await EnclosureLoginProbe().probe($0) }

    /// Builds the `AVURLAsset` `playEpisode` hands to the player.
    ///
    /// Injectable because the header decision is otherwise unobservable:
    /// `AVURLAssetHTTPHeaderFieldsKey` cannot be read back off a constructed
    /// asset, so a test has no way to assert which credentials — if any — were
    /// attached to the final, post-redirect URL. Production and tests run the
    /// same call site; this is a seam, not a second implementation.
    @ObservationIgnored var assetFactory: (URL, [String: String]?) -> AVURLAsset = { url, headers in
        AVURLAsset(url: url, options: AudioManager.assetOptions(url: url, headers: headers))
    }

    /// Options for the streaming `AVURLAsset`: the `User-Agent` for this
    /// destination, plus the auth headers a protected feed needs.
    ///
    /// Streaming is the surface where a host otherwise cannot tell it is us at
    /// all. `AVURLAsset` does not pick up the CFNetwork default that
    /// `URLSession` supplies, so without this the request goes out as
    /// `AppleCoreMedia/...`, attributed to nobody.
    ///
    /// Pure and static for the same reason the factory above is injectable:
    /// `AVURLAsset` exposes no getter for the options it was constructed with,
    /// so this dictionary is the only thing a test can assert on.
    ///
    /// `AVURLAssetHTTPUserAgentKey` is a declared symbol (AVAsset.h:609). The
    /// header-fields key beside it is not — see :711 — and stays a literal.
    nonisolated static func assetOptions(url: URL, headers: [String: String]?) -> [String: Any] {
        var options: [String: Any] = [AVURLAssetHTTPUserAgentKey: HTTPUserAgent.forURL(url)]
        if let headers, !headers.isEmpty {
            options["AVURLAssetHTTPHeaderFieldsKey"] = headers
        }
        return options
    }

    // Remote command actions (AirPods double/triple-tap, lock screen controls)
    var nextTrackAction: RemoteCommandAction = .defaultNextTrack
    var previousTrackAction: RemoteCommandAction = .skipBack

    /// A seek that comes from outside the app's own UI: the lock screen's skip buttons and scrubber,
    /// AirPods and car skip actions, and "restart episode".
    enum RemoteSeek: Equatable {
        /// Scrub to an absolute position.
        case to(TimeInterval)
        /// Skip by a signed number of seconds.
        case relative(TimeInterval)
    }

    /// Where a `RemoteSeek` goes when the app has an owner for listening bookkeeping.
    ///
    /// `PlayerManager.seek(to:)` / `seekRelative(seconds:)` close the listening segment before the
    /// jump and open the next after it, so the distance jumped is not counted as listened content
    /// (`contentSec`). The remote handlers used to call `AudioManager.seek` directly and bypassed that,
    /// inflating the stats by every lock-screen skip and scrub. `PlayerManager` installs this and then
    /// calls back into `seek(to:)` / `seekRelative(seconds:)` here, which never call it again; when it
    /// is nil (no player, tests) the seek happens directly as before.
    @ObservationIgnored var onRemoteSeek: ((RemoteSeek) -> Void)?

    /// The one exit for every remote seek: the owner's hook when installed, else the engine directly.
    /// Only the remote entry points call it, never `seek(to:)` itself, so the owner's own calls into
    /// the engine cannot loop back here.
    private func remoteSeek(_ request: RemoteSeek) {
        if let onRemoteSeek {
            onRemoteSeek(request)
            return
        }
        switch request {
        case .to(let seconds): seek(to: seconds)
        case .relative(let delta): seekRelative(seconds: delta)
        }
    }

    /// Play or pause that comes from outside the app's own UI: the lock screen, AirPods, a car.
    enum RemoteTransport: Equatable {
        case play
        case pause
    }

    /// Where a lock-screen / headphone play or pause goes when the app has an owner for listening
    /// bookkeeping. `PlayerManager.pause()` closes the open listening segment and records the pause
    /// (position push, stats flush, now-playing); `PlayerManager.play()` opens the next segment. The
    /// remote handlers called the engine directly, so a pause from the lock screen left the segment open
    /// and the wall-clock time spent paused was recorded as listening (`durationSec`, which the server
    /// sums into listen time), and no pause was recorded at all. The owner installs this and calls back
    /// into `play()` / `pause()`, which never call it; nil (no player, tests) acts directly.
    @ObservationIgnored var onRemoteTransport: ((RemoteTransport) -> Void)?

    /// Lock-screen / headphone play.
    func handleRemotePlay() {
        if let onRemoteTransport { onRemoteTransport(.play) } else { play() }
    }
    /// Lock-screen / headphone pause.
    func handleRemotePause() {
        if let onRemoteTransport { onRemoteTransport(.pause) } else { pause() }
    }
    /// Lock-screen / headphone play-pause toggle: decided on the engine's state, delivered as a play or a pause.
    func handleRemoteTogglePlayPause() {
        if isPlaying { handleRemotePause() } else { handleRemotePlay() }
    }

    /// Lock-screen / headphone skip-forward, with the interval lifted out of its event.
    func handleRemoteSkipForward(_ interval: TimeInterval) { remoteSeek(.relative(interval)) }
    /// Lock-screen / headphone skip-back, with the interval lifted out of its event.
    func handleRemoteSkipBackward(_ interval: TimeInterval) { remoteSeek(.relative(-interval)) }
    /// Lock-screen scrubber, with the target lifted out of its event.
    func handleRemoteChangePlaybackPosition(_ position: TimeInterval) { remoteSeek(.to(position)) }
    
    /// Trim Silence for the episode playing **right now**.
    ///
    /// This is the transient tier, matching playback speed: a toggle from the mini player or CarPlay applies to what is
    /// playing and is written nowhere, and the next episode re-resolves from
    /// settings. The persistent choice is the podcast's own `trimSilence`.
    ///
    /// It used to be a placebo — its whole body set
    /// `audioTimePitchAlgorithm`, which selects a pitch-correction algorithm and
    /// removes no silence whatever. That is now handled by `AudioEffectsTap`,
    /// which actually detects gaps, and the pitch algorithm is chosen
    /// deliberately and separately where the player item is built.
    /// `AudioPlaceboGuardTests` pins the two apart so this cannot quietly become
    /// a placebo again.
    var skipSilenceEnabled: Bool = false {
        didSet {
            guard skipSilenceEnabled != oldValue else { return }
            audioEffects.parameters.trimSilenceEnabled = skipSilenceEnabled ? 1 : 0
            if skipSilenceEnabled { attachEffectsTapIfNeeded() }
            syncTrimSilenceActuator()
            // Hand the player back the user's rate, or a toggle-off mid-gap would
            // leave playback stuck fast.
            if !skipSilenceEnabled, isPlaying, player.rate != playbackRate { player.rate = playbackRate }
            onSkipSilenceChanged?(skipSilenceEnabled)
        }
    }

    /// Volume Boost for the episode playing right now. Same transient model.
    var volumeBoostEnabled: Bool = false {
        didSet {
            guard volumeBoostEnabled != oldValue else { return }
            audioEffects.parameters.volumeBoostEnabled = volumeBoostEnabled ? 1 : 0
            if volumeBoostEnabled { attachEffectsTapIfNeeded() }
        }
    }

    /// Owns the `MTAudioProcessingTap`. One instance for the manager's lifetime —
    /// the mix is re-attached per item, but the DSP state and the parameter block
    /// are stable, so nothing is allocated on an episode change.
    @ObservationIgnored let audioEffects = AudioEffectsTap()

    /// How many attach requests have been handed to `audioEffects`. The attach
    /// itself is async and fire-and-forget, so the request is the only
    /// deterministic observable a test has.
    @ObservationIgnored private var effectsTapAttachRequestCount = 0
    var testableEffectsTapAttachRequests: Int { effectsTapAttachRequestCount }

    /// Voice Boost for the episode playing right now. Same
    /// transient model as `volumeBoostEnabled`: the persistent choice is the
    /// podcast's `voiceBoost` over the global default.
    var voiceBoostEnabled: Bool = false {
        didSet {
            guard voiceBoostEnabled != oldValue else { return }
            audioEffects.parameters.voiceBoostEnabled = voiceBoostEnabled ? 1 : 0
            if voiceBoostEnabled { attachEffectsTapIfNeeded() }
        }
    }

    /// Normalize Loudness for the episode playing right now.
    var normalizeLoudnessEnabled: Bool = false {
        didSet {
            guard normalizeLoudnessEnabled != oldValue else { return }
            audioEffects.parameters.normalizeLoudnessEnabled = normalizeLoudnessEnabled ? 1 : 0
            if normalizeLoudnessEnabled { attachEffectsTapIfNeeded() }
        }
    }

    /// Applies every effect resolved for the incoming episode. Called from
    /// `PlayerManager` alongside the skip/speed resolution, so a per-podcast
    /// override takes effect on the episode it belongs to rather than the one
    /// after it.
    func applyAudioEffects(_ effects: AudioEffectSelection) {
        skipSilenceEnabled = effects.trimSilence
        volumeBoostEnabled = effects.volumeBoost
        voiceBoostEnabled = effects.voiceBoost
        normalizeLoudnessEnabled = effects.normalizeLoudness
    }

    // MARK: - Trim Silence actuation
    //
    // ⚠️ A tap cannot remove silence: it is handed a fixed frame count and can
    // change sample values, not the timeline. So the tap only *detects*, and the
    // actuator is the player rate — applied here, on the main actor.
    //
    // The sharp edge is that rate is user-visible state: it feeds
    // MPNowPlayingInfoCenter and is what the speed grids and CarPlay's ± buttons
    // read. `playbackRate` therefore always holds the USER's rate and is never
    // written here; only `player.rate` moves. Getting this wrong shows up as the
    // speed control drifting on its own.

    @ObservationIgnored private var trimSilenceTimer: DispatchSourceTimer?
    @ObservationIgnored private let trimSilenceRate = TrimSilenceRateController(gapMultiplier: 3.0)

    /// Whether the session's current output route includes AirPlay, cached on
    /// every route change so the 50 ms actuator never queries the session.
    @ObservationIgnored private var outputRouteIsAirPlay = false
    var outputRouteIsAirPlayForTest: Bool { outputRouteIsAirPlay }

    /// Reads the live route. Injectable: the Simulator cannot stage an AirPlay
    /// route, so tests swap the reader.
    @ObservationIgnored var currentRouteIsAirPlay: () -> Bool = {
        #if os(iOS)
        return AVAudioSession.sharedInstance().currentRoute.outputs.contains { $0.portType == .airPlay }
        #elseif os(macOS)
        return MacAirPlayRoute.currentOutputIsAirPlay()
        #else
        return false
        #endif
    }

    /// Re-reads the output route into the cached flag the Trim Silence actuator consults.
    func refreshOutputRouteIsAirPlay() {
        let wasAirPlay = outputRouteIsAirPlay
        outputRouteIsAirPlay = currentRouteIsAirPlay()
        if wasAirPlay != outputRouteIsAirPlay {
            logger.info("Output route — airPlay: \(wasAirPlay) → \(self.outputRouteIsAirPlay)")
        }
    }

    /// 50 ms. The existing 0.5 s periodic observer is far too coarse to reuse:
    /// leaving a gap late clips the start of the next word, which is exactly the
    /// artefact that makes a trim-silence feature feel broken.
    private static let trimSilencePollInterval: TimeInterval = 0.05

    /// The poll runs only while there is something to actuate: Trim Silence on and the engine playing. Called from
    /// `skipSilenceEnabled` and `isPlaying`'s `didSet`s, which fire on same-value writes too, so it does nothing when
    /// the timer already matches. It only creates or cancels the timer and never writes `player.rate`: a rate written
    /// as playback starts lands on an item that may not be ready (the "silent stop"), and the actuator's own rate
    /// writes come back here through the rate KVO.
    private func syncTrimSilenceActuator() {
        if skipSilenceEnabled && isPlaying {
            if trimSilenceTimer == nil { startTrimSilenceActuator() }
        } else if trimSilenceTimer != nil {
            stopTrimSilenceActuator()
        }
    }

    private func startTrimSilenceActuator() {
        let timer = DispatchSource.makeTimerSource(queue: .main)
        timer.schedule(deadline: .now() + Self.trimSilencePollInterval,
                       repeating: Self.trimSilencePollInterval)
        timer.setEventHandler { [weak self] in
            MainActor.assumeIsolated { self?.applyTrimSilenceRate() }
        }
        trimSilenceTimer = timer
        timer.resume()
    }

    private func stopTrimSilenceActuator() {
        trimSilenceTimer?.cancel()
        trimSilenceTimer = nil
    }

    private func applyTrimSilenceRate() {
        guard isPlaying else { return }
        // AirPlay renders the audio on the receiver: every rate write forces
        // it to resync (a dropout mechanism), and the tap is not guaranteed to
        // run there, so `inSilenceGap` can be stale. Hold the user's rate for
        // the whole AirPlay stretch — restoring it first, or a handoff
        // mid-gap would leave the engine stuck at the gap rate.
        if outputRouteIsAirPlay {
            if abs(player.rate - playbackRate) > 0.001 { player.rate = playbackRate }
            return
        }
        let inGap = audioEffects.parameters.inSilenceGap != 0
        let target = trimSilenceRate.effectiveRate(userRate: playbackRate, isInGap: inGap)
        if abs(player.rate - target) > 0.001 { player.rate = target }
    }

    // Callback for when media item changes (used by PlayerManager for sync)
    var onItemChanged: ((QueueItem?) -> Void)?

    /// Fired with the episode being **left**, immediately before `currentItem` is replaced.
    ///
    /// `onItemChanged` names the episode arriving; nothing named the one departing, so the
    /// only record of it was a snapshot `PlayerManager` had taken when that episode
    /// *started* — its resume position, not where the listener actually got to. The push
    /// that clears its `nowPlaying` therefore asserted a stale position with a fresh event
    /// time, which the server merges as a rewind.
    ///
    /// This is the one moment the outgoing episode and its live position both still exist.
    var onItemWillChange: ((QueueItem) -> Void)?

    /// Callback for every genuine position tick (used by `ChapterCoordinator`
    /// to detect chapter boundary crossings — see `ChapterCoordinator.attach(to:)`).
    /// Fired from the SAME periodic time observer that assigns `currentPosition`
    /// below (`:readyToPlay`-gated, ~0.5s cadence) — deliberately not a
    /// `didSet` on `currentPosition` itself, which also fires from `playEpisode`'s
    /// synchronous seed assignment before the player item is ready, i.e. before
    /// `onItemChanged` has had a chance to load the NEW item's chapters.
    var onPositionChanged: ((TimeInterval) -> Void)?

    /// Where every clip row goes instead of the ordinary load. A clip row's episode fields describe its SOURCE episode, so
    /// loading it would play the whole episode from the clip's start. `playEpisode` is the one entry all play paths reach (a
    /// tap, Next, the end of the episode before it), and it hands the row here, tells the router whether the listener chose
    /// it or the queue arrived at it, and does nothing else: the router decides what a clip row means. Asked only when the
    /// item changes, never per tick. Nil until the run driver installs one, and with none a clip row is skipped, never loaded.
    @ObservationIgnored var clipRowRouter: ((QueueItem, ClipRowEntry) -> Void)?

    // Callback for when an episode completes
    var onEpisodeCompleted: ((QueueItem) -> Void)?

    /// Raised right after `onEpisodeCompleted`, and only when the episode finished *naturally*: the
    /// item ran out, or Skip Outro reached its outro mark. Never for a manual mark-played, the next
    /// button, leaving the episode near its end, or a completion that arrived over sync. That is the
    /// difference Archive on Complete turns on, which is why it is its own hook and not a flag on
    /// `onEpisodeCompleted`: that one fires for all of them.
    @ObservationIgnored var onEpisodeFinishedNaturally: ((QueueItem) -> Void)?
    
    /// Raised on the false→true edge of `isPlaying` only: a play or a resume, never a repeat `true` and never a tick of the
    /// periodic time observer. The "Get started" played latch hangs off it (`SettingsManager.recordPlaybackStarted`).
    @ObservationIgnored var onPlaybackStarted: (() -> Void)?
    
    // Callback for when the queue changes (used by CarPlay to refresh)
    var onQueueChanged: (() -> Void)?
    
    /// Callback for when queue membership or order changes (add/remove/reorder).
    /// Does NOT fire for position-only updates. Use this for server push triggers
    /// to avoid unnecessary network traffic during active playback.
    var onQueueMembershipChanged: (() -> Void)?
    
    /// The Mac's Now Playing state sink. `MPNowPlayingInfoCenter.playbackState`
    /// "only applies on macOS", where no audio session carries the state, so `MacNowPlaying`
    /// installs this at launch. It stays nil on iPhone and iPad, which never set the property.
    /// Called on a change only, and never from the 0.5 s progress tick.
    var onNowPlayingPlaybackStateChanged: ((MPNowPlayingPlaybackState) -> Void)?
    /// The last state passed to `onNowPlayingPlaybackStateChanged`, so each change reports once.
    @ObservationIgnored private var lastReportedPlaybackState: MPNowPlayingPlaybackState?

    // Callback for when playback rate changes (used by CarPlay to refresh buttons)
    var onPlaybackRateChanged: ((Float) -> Void)?
    
    // Callback for when skip-silence is toggled (used by CarPlay to refresh buttons)
    var onSkipSilenceChanged: ((Bool) -> Void)?
    
    /// Optional gate for auto-advance. Return false to stop playback
    /// instead of advancing to the next queued episode.
    /// Used by the sleep timer's "DriftOff Mode".
    var shouldAutoAdvanceToNextEpisode: (() -> Bool)?

    /// Donates playback intents to the system so episodes appear in
    /// Control Center media suggestions. Nil in tests by default.
    @ObservationIgnored var mediaIntentDonor: MediaIntentDonating?

    /// Telemetry callback for playback errors.
    /// Parameters: (episodeUrl, episodeGuid, podcastUrl, errorDescription, recoveryAttempt)
    var onPlaybackError: ((String?, String?, String?, String, Int) -> Void)?
    
    // MARK: - Persistence Keys
    
    private static let queueKey = "savedQueue"
    private static let currentItemKey = "savedCurrentItem"
    private static let currentPositionKey = "savedCurrentPosition"
    private static let playbackEventTimeKey = "savedPlaybackEventTime"
    /// `heardSinceStart`, saved beside the current item as `["id": episode id, "seconds": count]`.
    private static let heardSinceStartKey = "savedHeardSinceStart"
    /// `leftByNext`, as a sorted array of episode ids.
    private static let leftByNextKey = "savedLeftByNext"

    // MARK: - Init

    /// Clock used to stamp `playbackEventTime`. Injectable so tests can drive
    /// event-time ordering deterministically.
    private let now: () -> Date
    private let queueDefaults: UserDefaults
    private let queueSnapshotStore: QueueSnapshotStore
    let queuePersistenceReadOnly: Bool
    private let queueTransitionProtection: @MainActor (String) -> (@Sendable () -> Void)?

    init(
        now: @escaping () -> Date = { Date() },
        urlResolver: any EpisodeURLResolving = URLResolver(),
        sessionActivator: any AudioSessionActivating = AVAudioSessionActivator(),
        queueDefaults: UserDefaults? = nil,
        queueSnapshotStore: QueueSnapshotStore? = nil,
        queuePersistenceReadOnly: Bool = false,
        queueTransitionProtection: @escaping @MainActor (String) -> (@Sendable () -> Void)? = { AudioManager.acquireQueueTransitionProtection($0) }
    ) {
        self.now = now
        let isUnitTest = NSClassFromString("XCTestCase") != nil
        let resolvedDefaults: UserDefaults
        if let queueDefaults {
            resolvedDefaults = queueDefaults
        } else if isUnitTest {
            // Each ordinary test owns both authorities; late mirrors cannot pollute another case.
            resolvedDefaults = AppLaunchPersistencePolicy.makeIsolatedAudioTestDefaults()
        } else {
            resolvedDefaults = .standard
        }
        self.queueDefaults = resolvedDefaults
        let store: QueueSnapshotStore
        if let queueSnapshotStore {
            store = queueSnapshotStore
        } else {
            let file: URL
            if isUnitTest {
                file = FileManager.default.temporaryDirectory.appendingPathComponent("AudioManagerTests-\(UUID())/queue-v1.json")
            } else {
                file = URL.applicationSupportDirectory.appendingPathComponent("YourPods/Playback/queue-v1.json")
            }
            store = QueueSnapshotStore(fileURL: file, legacy: QueueLegacyState(capturing: resolvedDefaults),
                                       readOnly: queuePersistenceReadOnly)
        }
        self.queueSnapshotStore = store
        self.queuePersistenceReadOnly = queuePersistenceReadOnly || store.readOnly
        self.queueTransitionProtection = queueTransitionProtection
        self.urlResolver = urlResolver
        self.sessionActivator = sessionActivator
        self.playbackEventTime = now()
        setupAudioSession()
        setupRemoteCommands()
        setupPlayerObservers()
        setupMediaServicesResetObserver()
        observeFeedCredentialChanges()
        startPersistenceTimer()
        beginQueueRestoration()
    }
    
    // A plain deinit runs on whichever thread drops the last reference, not necessarily main
    // (DeinitIsolationGuardTests); `isolated` has the runtime hop to the main actor first.
    isolated deinit {
        queueBootstrap?.cancel()
        queueWrite?.cancel()
        if let timeObserver {
            player.removeTimeObserver(timeObserver)
        }
        itemObservers.forEach { $0.invalidate() }
        persistenceTimer?.invalidate()
        feedPrivacyTask?.cancel()
        if let feedCredentialsObserver { NotificationCenter.default.removeObserver(feedCredentialsObserver) }
    }
    
    // MARK: - Audio Session
    
private let isRunningTests = NSClassFromString("XCTestCase") != nil

    private func setupAudioSession() {
        #if os(iOS)
        // Configure only. Activating a `.playback` session interrupts another app's
        // audio, so it waits for a play request: play(), playEpisode(autoPlay:) and
        // auto-advance each activate. The category is still set here so that an
        // engine started before its activation lands plays as `.playback`, not
        // SoloAmbient. Neither synchronous framework call occupies MainActor.
        Task { await sessionActivator.configure() }
        player.allowsExternalPlayback = true
        // Remote registration must remain synchronous for CarPlay/lock-screen metadata.
        if !isRunningTests {
            UIApplication.shared.beginReceivingRemoteControlEvents()
        }
        #endif
    }

    // MARK: - Media Services Reset

    /// Subscribe to `mediaserverd` restarts.
    ///
    /// When the media server dies, every AVFoundation object this process holds is
    /// orphaned. Nothing else tells us: `player.play()` still returns without error,
    /// `rate` stays 0, no `\.rate` KVO fires (it never changes), no item-failed
    /// notification arrives, and `setActive(true)` *succeeds* against the reset
    /// session's default category. This notification is the only signal, and without
    /// it the app is structurally unable to recover in-process — the user's only
    /// remedy is a force-quit.
    private func setupMediaServicesResetObserver() {
        #if os(iOS)
        mediaServicesResetCancellable = NotificationCenter.default
            .publisher(for: AVAudioSession.mediaServicesWereResetNotification)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                self?.testableHandleMediaServicesReset()
            }
        #endif
    }

    /// Identity of the live player. The only observable proof that a rebuild
    /// happened — an orphaned instance answers every call successfully while
    /// producing no audio, so behaviour cannot distinguish it from a healthy one.
    var testablePlayerIdentity: ObjectIdentifier { ObjectIdentifier(player) }

    /// Dispose the orphaned audio stack and build a new one, then resume where the
    /// listener was.
    ///
    /// Apple's required remedy for a media-services reset: discard the player,
    /// re-apply the session category/mode/policy, re-activate, and reload. Category
    /// re-application is not optional — the reset drops the session back to its
    /// default, so a bare `setActive(true)` would "succeed" into a category that
    /// does not play in the background. Re-activation rides on the reload, so a
    /// reset while paused claims nothing (it would interrupt another app's audio).
    func testableHandleMediaServicesReset() {
        logger.error("Media services were reset — rebuilding the audio stack")

        // What to restore. Capture before anything below can clobber it.
        //
        // Intent, not `isPlaying`: that is a lagging KVO mirror of the engine's rate, false
        // for a load begun from paused and for the whole of an advance, which is exactly when
        // the invalidation below aborts work the listener is waiting on. The reload task
        // already tests `wantsPlayback`; the outer gate must agree with it.
        let wantedPlayback = wantsPlayback
        let resumeItem = currentItem
        let resumePosition = currentPosition
        // An advance that has not entered `playEpisode` yet (it is waiting on session
        // activation) leaves the FINISHED episode as `currentItem`. Its target is the head
        // of Up Next, and reloading `currentItem` would replay the episode that just ended. The advance re-issued below
        // does not carry a SkipToNext's return of the episode it leaves, which is then dropped (a stated residual).
        let pendingAdvanceTarget = isAdvancingQueue && !isLoadingNewEpisode ? episodeNextWillPlay : nil

        // Loads awaiting session activation, URL resolution or seek belong to
        // the old player. Invalidate them before replacing it; a late completion
        // must neither reload it nor clear a newer load's transition state.
        invalidatePendingEpisodeWork()

        // Tear down everything bound to the orphaned player.
        if let timeObserver {
            player.removeTimeObserver(timeObserver)
        }
        timeObserver = nil
        itemObservers.forEach { $0.invalidate() }
        itemObservers.removeAll()
        cancellables.removeAll()
        player.pause()
        player.removeAllItems()

        // The rebuilt player is empty and stopped. Say so before re-subscribing:
        // `handleCurrentItemChanged` reads `isPlaying` and would read the new
        // player's nil item as queue exhaustion, silently marking the episode
        // played. A false `isPlaying` also traps `togglePlayPause()` into sending
        // the user's next play tap to `pause()`.
        isPlaying = false
        isBuffering = false
        pendingPlaybackRate = nil
        wasPlayingBeforeInterruption = false

        player = AVQueuePlayer()
        setupAudioSession()      // re-applies category/mode/policy; the reload below activates, only if playback was wanted
        setupPlayerObservers()   // re-binds the time observer and KVO to the NEW player
        // Remote commands survive: MPRemoteCommandCenter is process-global, not
        // player-bound, and beginReceivingRemoteControlEvents() rides in setupAudioSession().

        guard wantedPlayback, let resumeItem else { return }
        if let next = pendingAdvanceTarget {
            logger.info("Resuming the advance to \(next.title) after media services reset")
            startQueueTransition(next, autoPlay: true, reactivate: false, name: "MediaServicesReset")
            return
        }
        logger.info("Reloading \(resumeItem.title) at \(resumePosition)s after media services reset")
        let generation = playEpisodeGeneration
        let requestedPlayer = player
        Task {
            guard !Task.isCancelled, self.wantsPlayback,
                  self.playEpisodeGeneration == generation, self.player === requestedPlayer,
                  self.currentItem?.id == resumeItem.id else { return }
            await self.playEpisode(resumeItem, initialPosition: resumePosition)
        }
    }

    // MARK: - Remote Commands (Lock Screen, CarPlay, AirPods)
    
    private func setupRemoteCommands() {
        let commandCenter = MPRemoteCommandCenter.shared()
        
        // Handlers are @Sendable: MPRemoteCommand's block isn't NS_SWIFT_SENDABLE, so an
        // isolated closure here would trap in Swift 6 mode if MediaPlayer called it off
        // main. performOnMainActor runs synchronously when we are already on main.
        // Values are lifted out of the event first: MPRemoteCommandEvent subclasses aren't
        // Sendable, so they must not cross into the main-actor closure.
        commandCenter.playCommand.addTarget { @Sendable [weak self] _ in
            performOnMainActor { [weak self] in self?.handleRemotePlay() }
            return .success
        }
        
        commandCenter.pauseCommand.addTarget { @Sendable [weak self] _ in
            performOnMainActor { [weak self] in self?.handleRemotePause() }
            return .success
        }
        
        commandCenter.togglePlayPauseCommand.addTarget { @Sendable [weak self] _ in
            performOnMainActor { [weak self] in self?.handleRemoteTogglePlayPause() }
            return .success
        }
        
        commandCenter.skipForwardCommand.preferredIntervals = [NSNumber(value: skipIntervals.forward)]
        commandCenter.skipForwardCommand.addTarget { @Sendable [weak self] event in
            guard let interval = (event as? MPSkipIntervalCommandEvent)?.interval else { return .commandFailed }
            performOnMainActor { [weak self] in self?.handleRemoteSkipForward(interval) }
            return .success
        }
        
        commandCenter.skipBackwardCommand.preferredIntervals = [NSNumber(value: skipIntervals.backward)]
        commandCenter.skipBackwardCommand.addTarget { @Sendable [weak self] event in
            guard let interval = (event as? MPSkipIntervalCommandEvent)?.interval else { return .commandFailed }
            performOnMainActor { [weak self] in self?.handleRemoteSkipBackward(interval) }
            return .success
        }
        
        commandCenter.changePlaybackPositionCommand.addTarget { @Sendable [weak self] event in
            guard let position = (event as? MPChangePlaybackPositionCommandEvent)?.positionTime else { return .commandFailed }
            performOnMainActor { [weak self] in self?.handleRemoteChangePlaybackPosition(position) }
            return .success
        }
        
        commandCenter.nextTrackCommand.addTarget { @Sendable [weak self] _ in
            performOnMainActor { [weak self] in self?.executeRemoteAction(self?.nextTrackAction ?? .defaultNextTrack) }
            return .success
        }
        
        commandCenter.previousTrackCommand.addTarget { @Sendable [weak self] _ in
            performOnMainActor { [weak self] in self?.executeRemoteAction(self?.previousTrackAction ?? .skipBack) }
            return .success
        }
        
        // Playback rate (CarPlay, external accessories)
        commandCenter.changePlaybackRateCommand.isEnabled = true
        commandCenter.changePlaybackRateCommand.supportedPlaybackRates = Self.availableRates.map { NSNumber(value: $0) }
        commandCenter.changePlaybackRateCommand.addTarget { @Sendable [weak self] event in
            guard let rate = (event as? MPChangePlaybackRateCommandEvent)?.playbackRate else { return .commandFailed }
            performOnMainActor { [weak self] in self?.setPlaybackRate(rate) }
            return .success
        }
    }
    
    /// Sets the resolved skip distances (`skipIntervals`) and the intervals the lock screen, CarPlay and headphones offer.
    /// The only writer of `skipIntervals`. Called by `playEpisode` with the resolver's answer and by `PlayerManager`'s skip
    /// tracking when the loaded episode's show, that show's setting or a global changes; `onSkipIntervalsChanged` runs only
    /// when the pair actually changed.
    func updateRemoteCommandIntervals(forward: Int, backward: Int) {
        let commandCenter = MPRemoteCommandCenter.shared()
        commandCenter.skipForwardCommand.preferredIntervals = [NSNumber(value: forward)]
        commandCenter.skipBackwardCommand.preferredIntervals = [NSNumber(value: backward)]
        let resolved = SkipIntervals(forward: forward, backward: backward)
        guard resolved != skipIntervals else { return }
        skipIntervals = resolved
        onSkipIntervalsChanged?(resolved)
    }
    
    // MARK: - Player Observers
    
    /// The player's clock ticked: audio actually came out of the engine at
    /// `seconds`. The ONE writer of `observedPlaybackPosition` — extracted from the
    /// periodic time observer's closure so that single write has a name, a doc
    /// comment, and a seam a test can drive without 30 seconds of real playback.
    ///
    /// Callers other than the observer must not exist. Anything that *sets* a
    /// position without the engine having produced it (a seek target, a queue-item
    /// snapshot, a position adopted from another device) belongs in
    /// `currentPosition` only — see `observedPlaybackPosition`.
    ///
    /// The displayed position is written unconditionally; only the *evidence of
    /// played audio* is gated, on the two ways a tick can report a position the
    /// engine never played:
    ///
    /// 1. `engineIsRunning == false` — the clock can be moved with the engine
    ///    stopped (`adoptRemotePosition`'s seek is exactly that, and a dead stream's
    ///    rate is 0). Nothing was produced, so nothing is credited or marked.
    /// 2. a jump — the engine IS running, but the clock moved further in one tick
    ///    than playback can move it (an adopt or a seek landing on a live item).
    ///    The outage mark travels with the jump so the jump earns nothing while
    ///    progress earned before it survives.
    private func recordObservedPlaybackTime(_ seconds: TimeInterval, engineIsRunning: Bool) {
        currentPosition = seconds

        guard engineIsRunning else { heardAnchor = nil; return }
        // The engine produced this position: it has been heard. A conditional write, on the 0.5 s observer path.
        if positionAwaitsObservation { positionAwaitsObservation = false }
        countHeard(upTo: seconds)

        if let previous = observedPlaybackPosition,
           abs(seconds - previous) > Self.maxObservedTickJumpSeconds {
            logger.debug("Player clock jumped \(seconds - previous)s in one tick — not played audio")
            if let lastFailure = lastFailurePosition {
                lastFailurePosition = lastFailure + (seconds - previous)
            }
        }
        observedPlaybackPosition = seconds
    }

    /// Add a running tick's step to `heardSinceStart` when it is normal forward playback. A step counts only when it moves
    /// forward by no more than the playback clock could have played since the last tick, plus a second (`elapsed × speed +
    /// 1 s`, the web's rule). On the 0.5 s observer path: one clock read and arithmetic on unobserved fields, no I/O.
    private func countHeard(upTo seconds: TimeInterval) {
        guard currentItem?.isPlaylistSegment != true else { return }
        let at = now()
        if let anchor = heardAnchor {
            let step = seconds - anchor.position
            if step > 0, step <= at.timeIntervalSince(anchor.at) * Double(playbackRate) + 1 {
                heardSinceStart += step
            }
        }
        heardAnchor = (seconds, at)
    }

    /// True when playback has reached the point where the user's configured outro begins.
    ///
    /// Single definition on purpose. This predicate used to be written out twice — once
    /// inline in the periodic time observer below, once in `testableShouldSkipOutro()`
    /// under a comment reading *"IMPORTANT: This MUST stay in sync with the real
    /// detection code"* — so every skip-outro test drove a copy of the rule rather than
    /// the rule itself, and could stay green while production drifted. It is exactly the
    /// repair already made to `isSpuriousCompletion`, two declarations further down, and
    /// missed here at the time.
    ///
    /// Reads `currentPosition` rather than taking a position: the observer writes the
    /// tick into it (via `recordObservedPlaybackTime`) before asking, so the two are the
    /// same value, and a predicate with no parameters cannot be handed the wrong one.
    ///
    /// The bound in `skipOutroIsApplicable` is load-bearing, not defensive. Nothing
    /// on the path from the setting to here clamps the value — both Steppers accept
    /// `0...999`, `QueueItem.skipOutroSeconds` is a bare `Int`, and `skipOutroSeconds` is
    /// assigned raw from the settings resolver — so an outro longer than the episode puts
    /// the mark at a *negative* position, which every real position is already past. The
    /// episode then skips on the first ready tick and, because skip-outro is a completing
    /// advance, is marked played with no audio played. The realistic shape is not a typo:
    /// it is a five-minute outro set on a show whose feed also carries ninety-second
    /// trailers, which are then permanently unplayable. The web client has always had
    /// this guard and its behaviour is the correct one.
    private var hasReachedSkipOutroMark: Bool {
        // Suspended while a clip is armed: skip-outro is a *completing* advance, and a
        // clip that runs into the outro would otherwise be cut short AND marked played.
        // The clip's own end governs until the bound is gone.
        guard skipOutroIsApplicable, !isAdvancingQueue, !clipState.isArmed(for: currentItem?.id),
              currentItem?.isPlaylistSegment != true else { return false }
        return currentPosition >= currentDuration - Double(skipOutroSeconds)
    }

    // MARK: - Clip bound

    /// True when an armed clip's playhead has reached its end.
    ///
    /// Shares the periodic observer with Skip Outro rather than adding a boundary
    /// observer of its own, so the pause lands on the first 0.5s tick at or past `tEnd`.
    /// A plain `>=` is enough — no crossing detection — because every route that moves the
    /// playhead outside the clip without playing through it (a seek, a remote adopt, a
    /// different episode) clears the bound first.
    private var hasReachedClipEnd: Bool {
        guard case .armed(let itemId, let range) = clipState,
              currentItem?.id == itemId, !isAdvancingQueue else { return false }
        return currentPosition >= Double(range.endSec)
    }

    /// The clip reached its end: pause there and offer Replay Clip / Play Full Episode.
    ///
    /// A pause and nothing else. It fires no completion, advances nothing and marks
    /// nothing played — `.ended` also keeps the position-based leave rules off this
    /// episode (see `ClipPlaybackState.covers`). The bound itself is dropped here, so
    /// any plain play afterwards — lock screen, CarPlay, the watch — continues the full
    /// episode instead of pausing again at the same spot.
    private func finishClip() {
        guard case .armed(let itemId, let range) = clipState,
              let item = currentItem, item.id == itemId else { return }
        if range.onEnd == .handOff {
            // A playlist moment: report once (`.ended` stops the re-fire) and let the
            // playlist load the next one. Silence the engine without dropping intent, so no
            // uncurated audio plays while the next moment resolves; the next load's
            // `play()` restarts it, and a playlist with nothing left pauses properly.
            logger.notice("⟦PLAYLIST⟧ moment reached its end \(range.endSec)s at \(Int(self.currentPosition))s on \(item.title) — handing off; not a completion")
            clipState = .ended(itemId: itemId, range: range)
            if let onSegmentEvent {
                player.pause()
                onSegmentEvent(.reachedEnd(itemId: itemId))
            } else {
                pause()
            }
            return
        }
        logger.notice("⟦CLIP⟧ reached the end of \(range.startSec)s–\(range.endSec)s at \(Int(self.currentPosition))s on \(item.title) — pausing; not a completion")
        clipState = .ended(itemId: itemId, range: range)
        pause()
        onClipEnded?(item)
    }

    /// Drop any clip state, logging why. No-op when there is none.
    private func clearClip(reason: String) {
        guard clipState != .none else { return }
        logger.info("⟦CLIP⟧ cleared — \(reason)")
        clipState = .none
    }

    /// The listener chose the whole episode by some route other than the affordance —
    /// e.g. tapped Play on it in a list. `PlayerManager` calls this before loading.
    func dropClip(reason: String) {
        clearClip(reason: reason)
    }

    /// Arm, keep or clear the clip as a load of `itemId` begins.
    ///
    /// Runs after the leave hook, which must still see the outgoing episode's clip state.
    /// A reload of the SAME episode without a clip — stream recovery, the Retry button,
    /// a media-services reset — keeps the bound: it is still the clip being played.
    private func updateClipForLoad(of itemId: String, clip: PlaybackClipRange?) {
        if let clip {
            clipState = .armed(itemId: itemId, range: clip)
            logger.info("⟦CLIP⟧ armed \(clip.startSec)s–\(clip.endSec)s on \(itemId)")
        } else if let clipItem = clipState.itemId, clipItem != itemId {
            clearClip(reason: "a different episode started")
        }
    }

    /// A seek that leaves the clip — or lands exactly on its end — drops it. A seek
    /// within `[start, end)` keeps it, so scrubbing inside a clip is still the clip.
    private func applySeekToClip(_ target: TimeInterval) {
        guard clipState != .none else { return }
        // A playlist moment keeps its bound through any seek (drift nudges, scrubbing):
        // its end still hands off, and a seek past it simply moves on to the next moment.
        guard clipState.range?.onEnd != .handOff else { return }
        if let range = clipState.range, clipState.itemId == currentItem?.id,
           target >= Double(range.startSec), target < Double(range.endSec) {
            return
        }
        clearClip(reason: "seek to \(Int(target))s left the clip")
    }

    /// Whether Skip Outro can apply to the current item at all — the setting is on, the
    /// episode's length is known, and the outro is genuinely shorter than the episode.
    ///
    /// Split out from `hasReachedSkipOutroMark` so that the *gate* and the *log line*
    /// that reports the gate read one condition rather than two hand-written copies of
    /// it. Stating the boundary twice is the same defect this predicate was extracted to
    /// fix, and a copy written for logging is no safer than a copy written for gating —
    /// it just fails later and more confusingly, by reporting a rule the app is no
    /// longer following.
    ///
    /// The outro must leave at least this much episode behind it to mean anything.
    ///
    /// **Chosen to sit above the 0.5s periodic-observer tick, not to absorb float error.**
    /// That distinction is the whole reason for the value and is why it is written here:
    /// "absorbs imprecision" invites the next reader to shrink it once they measure how
    /// small the imprecision actually is, and a tolerance below the sampling interval
    /// cannot change the outcome it exists to change — a 50ms epsilon would look careful
    /// and be inert, because the first tick that reports a ready item is already past it.
    ///
    /// It also has to stay under anything a listener could mean. Nobody configures an
    /// outro to leave half a second of episode, so between 0 and 1 second there is no
    /// intent to honour — only misconfiguration and a duration that did not land on a
    /// whole number. Absolute rather than proportional on purpose: a relative rule would
    /// reject a perfectly legitimate 2:58:00 mark on a three-hour episode, and neither
    /// thing being defended against scales with length.
    ///
    /// **The same value, for the same reason, on the web client** — agreed rather than
    /// each side picking its own, because two clients that share a formula and disagree
    /// about its boundary is the failure this rule exists inside, not a smaller version
    /// of it.
    /// Does advancing for this reason mark the outgoing episode played?
    ///
    /// `.finished` and `.skippedOutro` state the answer. `.byPosition` asks `EpisodeCompletionRule`, which is
    /// the same definition of "finished" the sync-apply paths use — deliberately one rule,
    /// because two functions that both decide completion is how this area acquired its
    /// previous defects.
    private func advanceCompletesCurrentItem(_ intent: AdvanceIntent) -> Bool {
        switch intent {
        case .finished, .skippedOutro:
            return true
        case .byPosition:
            // Inside a clip the position says where the clip was, not how much of the
            // episode was heard.
            if clipState.covers(currentItem?.id) {
                logger.info("Next-by-position during a clip — not a completion")
                return false
            }
            return EpisodeCompletionRule.leavingImpliesCompletion(
                positionSeconds: currentPosition,
                durationSeconds: currentDuration,
                skipOutroSeconds: skipOutroSeconds,
                completionRemainingSeconds: completionRemainingSeconds
            )
        }
    }

    /// The episode whose completion has already been reported for the transition in flight.
    ///
    /// A `.finished` skip fires the completion and *then* calls `playEpisode`, which reaches
    /// `completeIfLeavingImpliesIt` with the same outgoing episode still current — so
    /// without this, one episode ending produces two completions. Cleared when a new item
    /// becomes current, so returning to an episode later can still complete it: the marker
    /// describes one transition, not one episode for the process lifetime.
    private var completionFiredItemId: String?

    /// Whether this item's completion was already reported for the transition in flight —
    /// a progress row for it now would overwrite the finish.
    func completionAlreadyReported(for itemId: String) -> Bool {
        completionFiredItemId == itemId
    }

    /// The single place `onEpisodeCompleted` is raised, so the de-dupe cannot be forgotten
    /// at one of the four call sites the way a per-site check would be.
    ///
    /// - Parameter naturally: the episode ran out or Skip Outro reached its mark, as opposed to
    ///   the listener or a device saying it counts. Raises `onEpisodeFinishedNaturally` after
    ///   the completion, so the episode is already marked played when the hide lands.
    private func fireEpisodeCompleted(_ item: QueueItem, naturally: Bool) {
        guard !item.isPlaylistSegment else {
            logger.error("⟦PLAYLIST⟧ refused a completion for a playlist moment — \(item.title)")
            return
        }
        completionFiredItemId = item.id
        onEpisodeCompleted?(item)
        if naturally {
            onEpisodeFinishedNaturally?(item)
        }
    }

    /// The listener is leaving `outgoing` — did they finish it?
    ///
    /// Called from the two `onItemWillChange` sites, **after** the hand-over and for two
    /// independent reasons. The first is that `trackPreviousItem` has to capture the live
    /// position before `playEpisode` overwrites it. The second is the one that fails
    /// silently: both writes land on the same outbox key, so the completion has to be the
    /// *later* write or the progress action at the live position overwrites it — a finish
    /// correctly decided and then discarded, with no error and nothing in the log.
    ///
    /// This is what catches the listen that had no button: skipped past the content, paused,
    /// and left. A paused player that was seeked rather than played to the end posts no
    /// end-of-item notification, so nothing else in the app ever notices.
    private func completeIfLeavingImpliesIt(_ outgoing: QueueItem, applyingServerState: Bool = false) {
        // A reconcile adopting another device's now-playing episode is not this listener
        // leaving anything — nobody touched this device. `reconcileNowPlayingWithServer`
        // Case 2 has said so in its own doc comment since long before this hook existed:
        // "do NOT mark local as played — it may be legitimately in progress on this device."
        //
        // The harm is not hypothetical and it is not symmetric. Suppose another device
        // deliberately un-completes an episode this one is paused near the end of. This
        // device still holds the stale near-the-end position. A background refresh — no user
        // anywhere near the phone — would adopt the other device's episode, fire this hook
        // against the stale position, and push `completed: true`, undoing the un-complete.
        // That is a stale observation re-asserted under a fresh stamp, which the sync rules exist
        // to forbid, and it is the exact failure `CompletionAuthorityTests`
        // was written for. The episode simply completes later, when the listener really
        // does leave it on this device.
        guard !applyingServerState else {
            logger.debug("Leave hook: not completing \(outgoing.title) — this switch is applying server state, not the listener leaving")
            return
        }
        guard completionFiredItemId != outgoing.id else {
            logger.debug("Leave hook: \(outgoing.title) already reported for this transition")
            return
        }
        // A clip's stopping point is the sharer's `tEnd`, not the listener leaving the
        // episode near its end — a clip ending inside the completion window would
        // otherwise be marked played the moment the listener moved on.
        guard !clipState.covers(outgoing.id) else {
            logger.debug("Leave hook: not completing \(outgoing.title) — it was left from a clip, not from the episode")
            return
        }
        guard EpisodeCompletionRule.leavingImpliesCompletion(
            positionSeconds: currentPosition,
            durationSeconds: currentDuration,
            skipOutroSeconds: skipOutroSeconds,
            completionRemainingSeconds: completionRemainingSeconds
        ) else { return }

        logger.notice("Leaving \(outgoing.title) at \(Int(self.currentPosition))s of \(Int(self.currentDuration))s — counting it finished")
        fireEpisodeCompleted(outgoing, naturally: false)
    }

    private static let minimumOutroRemainderSeconds: TimeInterval = 1

    /// Whether Skip Outro can apply to the current item at all — the setting is on, the
    /// episode's length is known, and the outro leaves a meaningful amount of episode.
    ///
    /// Split out from `hasReachedSkipOutroMark` so that the *gate* and the *log line*
    /// that reports the gate read one condition rather than two hand-written copies of
    /// it. Stating the boundary twice is the same defect this predicate was extracted to
    /// fix, and a copy written for logging is no safer than a copy written for gating —
    /// it just fails later and more confusingly, by reporting a rule the app is no
    /// longer following.
    ///
    /// Written `outro + minimum <= duration` rather than `duration - outro >= minimum`
    /// although the two are identical: the subtracted form would put a second
    /// `currentDuration - ...` in this file, and `test_theMarkAndItsBound_areEachWrittenOnce`
    /// would fail — correctly, since two subtractions of the same pair of operands is
    /// precisely the drift it exists to catch.
    ///
    /// **Known residual, stated rather than papered over.** The two clients apply the
    /// same rule to the same setting and can still disagree, because they do not always
    /// agree about the *duration*: `AVFoundation` parses the container, while a browser
    /// estimates a VBR file's length from bitrate and size and can be out by seconds. No
    /// tolerance closes that — the divergence is in the input, not the comparison — so a
    /// report of "it skipped on web and not on my phone" is not answered by moving this
    /// number.
    private var skipOutroIsApplicable: Bool {
        skipOutroSeconds > 0
            && currentDuration > 0
            && Double(skipOutroSeconds) + Self.minimumOutroRemainderSeconds <= currentDuration
    }

    /// One tick of the periodic time observer, once the item is ready to play.
    ///
    /// Extracted from the observer closure so the boundary rules below run through ONE
    /// body in production and in tests (`testablePlayerTick`) — the skip-outro rule was
    /// once tested through a hand-copied predicate and drifted from production.
    private func handlePlayerTick(_ seconds: TimeInterval, engineIsRunning: Bool) {
        // `CMTime.seconds` is NaN for an invalid time and ±∞ for an indefinite one. Neither is a position, and
        // `currentPosition` reaches many trapping `Int(_:)` conversions, so the last real position stands.
        guard seconds.isFinite else {
            logger.debug("Ignoring a non-finite player tick (\(seconds))")
            return
        }
        if engineIsRunning, endOfActiveItemHandled { endOfActiveItemHandled = false }
        recordObservedPlaybackTime(seconds, engineIsRunning: engineIsRunning)
        publishNowPlayingProgressIfDrifted()
        onPositionChanged?(seconds)

        // Clip end first: a clip that runs into the outro must stop at its own end, and
        // while it is armed Skip Outro is suspended anyway (see `hasReachedSkipOutroMark`).
        if hasReachedClipEnd {
            finishClip()
            return
        }

        // Skip outro detection — the rule lives in `hasReachedSkipOutroMark`
        // and is not restated here. It reads the instance variable, which is
        // authoritative because playEpisode() updates it from settingsResolver
        // or QueueItem (QueueItem.skipOutroSeconds is Int, not Int?, so it
        // defaults to 0 and a ?? fallback would never fire), and it carries the
        // already-advancing guard that keeps a re-trigger from draining the queue.
        // Only a tick the engine produced counts: a paused scrub or an adopted position
        // also moves the clock, and no audio reached the mark.
        if engineIsRunning, hasReachedSkipOutroMark {
            logger.info("Skip outro triggered at \(seconds)s (skipOutro=\(self.skipOutroSeconds)s)")
            skipToNext(intent: .skippedOutro)
        }
    }

    /// A reading of the player's clock, from the item that produced it.
    ///
    /// Dropped unless `item` is the one `playEpisode` loaded for `currentItem` (see
    /// `activePlayerItem`). During an episode switch the clock is still the outgoing
    /// episode's, so it must not move `currentPosition`, reach the clip / Skip Outro
    /// predicates, or be published as the incoming episode's progress; until the incoming
    /// item is inserted `currentPosition` keeps the position `playEpisode` seeded.
    private func handlePlayerClock(_ seconds: TimeInterval, engineIsRunning: Bool, from item: AVPlayerItem) {
        guard isActivePlayerItem(item) else {
            logger.debug("Ignoring a player tick at \(seconds)s: it is not from the item loaded for \(self.currentItem?.title ?? "nil")")
            return
        }
        handlePlayerTick(seconds, engineIsRunning: engineIsRunning)
    }

    private func setupPlayerObservers() {
        // Periodic time observer (every 0.5s)
        timeObserver = player.addPeriodicTimeObserver(
            forInterval: CMTime(seconds: 0.5, preferredTimescale: 600),
            queue: .main
        ) { [weak self] time in
            MainActor.assumeIsolated {
                guard let self else { return }
                // Ignore the player clock until the item can actually play.
                // During load — and forever, when offline loading fails — the
                // player reports 0, which would clobber the seeded resume
                // position playEpisode wrote for CarPlay/lock screen.
                guard let item = self.player.currentItem, item.status == .readyToPlay else { return }
                // `player.rate` is the engine, not the intent: it drops to 0 the
                // instant a stream stalls or fails, and a programmatic seek on a
                // stopped player still ticks. Only a tick with the engine actually
                // running is evidence that audio was produced.
                self.handlePlayerClock(time.seconds, engineIsRunning: self.player.rate != 0, from: item)
            }
        }
        
        // Observe current item changes
        player.publisher(for: \.currentItem)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] item in
                self?.handleCurrentItemChanged(item)
            }
            .store(in: &cancellables)
        
        // Observe rate (playing/paused)
        player.publisher(for: \.rate)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] rate in
                self?.handlePlayerRateChange(rate)
            }
            .store(in: &cancellables)
        
        // Observe when the player reaches the end of its queue
        NotificationCenter.default.publisher(for: .AVPlayerItemDidPlayToEndTime)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] notification in
                guard let self,
                      !self.isAdvancingQueue,
                      !self.isLoadingNewEpisode,
                      let playerItem = notification.object as? AVPlayerItem,
                      // The item the load inserted, not `player.currentItem`: with `.advance` the engine may have
                      // dropped the finished item before this main-queue block runs. The notification retains it.
                      self.isActivePlayerItem(playerItem),
                      !self.endOfActiveItemHandled else { return }
                self.handlePlaybackCompleted()
            }
            .store(in: &cancellables)
        
        // Observe audio session interruptions (Siri, phone calls, alarms)
        #if os(iOS)
        NotificationCenter.default.publisher(for: AVAudioSession.interruptionNotification)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] notification in
                self?.handleAudioSessionInterruption(notification)
            }
            .store(in: &cancellables)
        #endif

        // Observe output route changes (pause when the current route disappears,
        // e.g. headphones pulled or a Bluetooth/AirPlay device dropped).
        #if os(iOS)
        // Seed the cached AirPlay flag: playback can start with the route
        // already on AirPlay, before any change notification ever fires.
        outputRouteIsAirPlay = currentRouteIsAirPlay()
        NotificationCenter.default.publisher(for: AVAudioSession.routeChangeNotification)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] notification in
                self?.handleRouteChange(notification)
            }
            .store(in: &cancellables)
        #endif

        // Observe playback errors
        NotificationCenter.default.publisher(for: .AVPlayerItemFailedToPlayToEndTime)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] notification in
                if let error = notification.userInfo?[AVPlayerItemFailedToPlayToEndTimeErrorKey] as? Error {
                    self?.handleItemFailure(from: notification.object as? AVPlayerItem, error: error)
                }
            }
            .store(in: &cancellables)
    }
    
    /// The engine's rate, mirrored into `isPlaying`. Internal for unit testing.
    ///
    /// A stop nobody asked for (a stream that dies under the listener) is
    /// an observation. The playhead holds `currentPosition` from this instant, and nothing else
    /// stamps it, so without this the frozen time stays at the last play while the position it
    /// is pushed with moved on. `pause()` and `stop()` stamp themselves and clear
    /// `wantsPlayback` before the engine reports the rate, and a cross-device adopt
    /// (`playEpisode(autoPlay: false, eventTime:)`) clears it before installing the other
    /// device's time, which a stamp here would re-brand as this device's.
    func handlePlayerRateChange(_ rate: Float) {
        if rate == 0, isPlaying, wantsPlayback {
            logger.info("Engine stopped under the listener at \(self.currentPosition)s — stamping the stop")
            stampPlaybackEvent()
        }
        isPlaying = rate > 0
        updateNowPlayingPlaybackState()
    }

    // MARK: - Persistence Timer
    
    private func startPersistenceTimer() {
        guard !queuePersistenceReadOnly else { return }
        persistenceTimer?.invalidate()
        persistenceTimer = Timer.scheduledTimer(withTimeInterval: 30, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, self.queueDirty || self.isPlaying else { return }
                self.persistQueue()
            }
        }
        // Fire during scrolling/tracking too — default mode pauses during UI interaction
        RunLoop.main.add(persistenceTimer!, forMode: .common)
    }
    
    // MARK: - Playback Controls
    
    #if os(iOS)
    /// Activates for a synchronous play request, then applies its deferred engine kick.
    @discardableResult
    func activatePlaybackSession() -> Task<Void, Never> {
        // Retain the exact player before scheduling so repeated resets cannot
        // reuse its identity while activation is still pending.
        let requestedPlayer = player
        return Task {
            await self.sessionActivator.activate()
            // Re-kick using live intent, never the lagging player rate.
            guard !Task.isCancelled, self.wantsPlayback,
                  self.player === requestedPlayer else {
                logger.debug("Dropped obsolete audio-session playback completion")
                return
            }
            self.startPlayerAtCurrentRate()
        }
    }
    #endif

    /// Waiting authorization does not commit a current selection or block normal paused restoration.
    var hasPendingListenerEpisodeSelection: Bool {
        guard let selection = listenerSelection else { return false }
        return selection.loadGeneration == nil && selection.generation == playEpisodeGeneration
    }
    var committedSelectionRevision: UInt64 { queueSelectionRevision }
    var playbackDecisionGeneration: UInt64 { playEpisodeGeneration }

    /// Reserve a listener choice before any authorization/source await. This is not a committed
    /// current-item selection: a cold snapshot may still restore the prior item normally, paused.
    func reserveListenerEpisodeSelection() -> UInt64 {
        invalidatePendingEpisodeWork()
        listenerSelection = (playEpisodeGeneration, nil, nil)
        return playEpisodeGeneration
    }

    func ownsListenerEpisodeSelection(_ generation: UInt64) -> Bool {
        guard let selection = listenerSelection else { return false }
        return selection.generation == generation
            && (selection.loadGeneration ?? selection.generation) == playEpisodeGeneration
    }

    func installListenerEpisodeSelection<Value: Sendable>(_ task: Task<Value, Never>, generation: UInt64) {
        guard ownsListenerEpisodeSelection(generation) else { task.cancel(); return }
        listenerSelection?.cancel = { task.cancel() }
    }

    func releaseListenerEpisodeSelection(_ generation: UInt64) {
        if listenerSelection?.generation == generation { listenerSelection = nil }
    }

    /// A newer listener decision invalidates both a scheduled advance and an
    /// already-entered load. Old completions may only clean up their own token.
    ///
    /// - Parameter keepingAdvance: `true` only for the `playEpisode` that an advance
    ///   (`startQueueTransition`) itself started. That load is the advance, so the re-entry
    ///   latch (`isAdvancingQueue`) must stay up until the transition's own task lowers it;
    ///   every other caller is a newer decision that supersedes the advance and lowers it.
    private func invalidatePendingEpisodeWork(keepingAdvance: Bool = false) {
        let cancelSelection = listenerSelection?.cancel
        listenerSelection = nil
        playEpisodeGeneration &+= 1
        isLoadingNewEpisode = false
        isLoadingNewEpisodeOwner = nil
        if !keepingAdvance {
            isAdvancingQueue = false
            advancingQueueOwner = nil
        }
        isBuffering = false
        cancelSelection?()
    }

    func play() {
        if hasPendingListenerEpisodeSelection { invalidatePendingEpisodeWork() }
        if queueRestorationState != .failed, deferPlaybackOperation({ $0.play() }) { deferredPlayGeneration = playEpisodeGeneration; return }
        recordMacPlaybackCommand()
        if currentItem?.isPlaylistSegment == true, segmentPlayInterceptor?() == true {
            logger.debug("Play taken by the segment driver")
            return
        }
        // Nothing in the engine, nothing current and nothing in Up Next: there is nothing to play.
        // Starting the (empty) engine and reporting `isPlaying` shows "playing" over silence on the
        // mini player and the lock screen, and the next press pauses nothing. Every production
        // caller of `play()` has an item (a list or CarPlay pick, a restored current item, a clip,
        // a segment), so this only ever refuses a press that has no target. It touches nothing: no
        // intent, no session claim, no playback-clock stamp.
        guard player.currentItem != nil || currentItem != nil || nextUpcomingItem != nil else {
            logger.info("Play ignored — nothing is loaded, current or queued")
            return
        }
        stampPlaybackEvent()   // local playback-state change
        // A Play press is a listen, even while the cold start's load (below) has not started the engine yet, so the
        // claim it makes (positionless until audio is heard) is not capped.
        liftRestoredClaimCap()
        // Every resume path lands here — lock screen, CarPlay, headphones, the watch,
        // Siri. After a clip has ended, "play" means keep listening: the bound is already
        // gone, and the Clip Ended affordance goes with it. Replay Clip re-arms BEFORE
        // calling this, so it is not `.ended` by the time it gets here.
        if case .ended(let itemId, let range) = clipState {
            if range.onEnd == .handOff, itemId == currentItem?.id {
                // Resuming at the end of the last moment must not run on into uncurated
                // episode audio — re-arm, so the next tick hands off again.
                clipState = .armed(itemId: itemId, range: range)
                logger.info("⟦PLAYLIST⟧ resumed at a moment's end — bound re-armed")
            } else {
                clearClip(reason: "resumed after the clip ended — continuing the full episode")
            }
        }
        wantsPlayback = true
        if currentItem?.isPlaylistSegment == true { onSegmentEvent?(.resumed) }
        // A load is in flight and has not inserted its own item yet. The engine is empty or still
        // holds the OUTGOING episode, and `currentItem` already names the incoming one: starting
        // the engine now plays the previous episode's audio under the new title (and reports
        // `isPlaying` for an episode that has not loaded) until the load replaces it, seconds
        // later on a slow network. The intent is recorded above; the load starts the engine itself
        // when it is ready, and honors this request even if it was begun paused.
        if isLoadingNewEpisode, activePlayerItem == nil {
            logger.info("Play while \(self.currentItem?.title ?? "an episode") is still loading — the load will start it")
            return
        }
        #if os(iOS)
        // Off the main actor, and deliberately not awaited: `play()` must stay
        // synchronous. `wantsPlayback`/`isPlaying` are set here and read by
        // `togglePlayPause()` and `handleItemReadyToPlay()`, and CarPlay's
        // cold-start path needs `play()` to return with metadata already set.
        activatePlaybackSession()
        #endif
        
        // Recovery gave up and left the failed item in the engine. Starting it again plays nothing and flips every
        // control to Pause over silence, so drop it: the cold start below reloads the episode at its position, which
        // clears the error and resets the retry budget, exactly as the in-app Retry does. Only the exhausted state
        // qualifies; "offline, will retry" keeps its own path.
        if errorMessage == PlaybackErrorCopy.playbackFailed, player.currentItem != nil, currentItem != nil {
            logger.info("Play after recovery gave up — reloading, as Retry does")
            player.removeAllItems()
        }

        // Cold-start bootstrap: AVPlayer has no item loaded but we have a restored currentItem.
        // Load and play the episode from the saved position.
        if player.currentItem == nil, let restoredItem = currentItem {
            // The current item already ended and its completion was reported, but its
            // successor never took over: the advance is still waiting on the audio session,
            // or a pause cancelled it. Cold-starting the finished episode would play its last
            // instant, end again at once and report the same completion a second time.
            //
            // Only while the playhead is still in the finished zone (the repo's one rule for
            // that, `EpisodeCompletionRule`, via `advanceCompletesCurrentItem`). If it has been
            // moved back into the episode meanwhile (a position adopted from another device,
            // a conflict resolution), the listener chose that place: resume THERE.
            if completionFiredItemId == restoredItem.id, advanceCompletesCurrentItem(.byPosition),
               let next = episodeNextWillPlay {
                if isAdvancingQueue {
                    logger.info("Play while \(restoredItem.title) is advancing to \(next.title) — the advance in flight starts it")
                } else {
                    logger.info("Play after \(restoredItem.title) finished — starting \(next.title), not replaying it")
                    startQueueTransition(next, autoPlay: true, reactivate: false, name: "ResumeAdvance")
                }
                return
            }
            logger.info("Cold-start play: bootstrapping from restored item at \(self.currentPosition)s")
            // Set Now Playing metadata SYNCHRONOUSLY before the async Task.
            // CPNowPlayingTemplate only renders metadata when the system recognizes
            // us as the "now playing" source. Without this, CarPlay pushes the template
            // before playEpisode runs and sees a blank music note.
            updateNowPlayingInfo(for: restoredItem)
            let generation = playEpisodeGeneration
            let requestedPlayer = player
            let position = currentPosition
            Task {
                guard !Task.isCancelled, self.wantsPlayback,
                      self.playEpisodeGeneration == generation, self.player === requestedPlayer,
                      self.currentItem?.id == restoredItem.id else { return }
                await self.playEpisode(restoredItem, initialPosition: position)
            }
            return
        }

        // Nothing loaded and nothing current. This is where a listener lands after "stop after
        // this episode" (`stop()` nils `currentItem` and keeps Up Next) or a relaunch from that
        // state, and then presses Play on AirPods, a car head unit or the Live Activity.
        // Starting an empty player and reporting `isPlaying` plays nothing and leaves the toggle
        // reading "playing", so the next press pauses silence. Start the head of Up Next, the
        // same thing `resumePlayback()` does for the widget and Siri, through the advance path
        // so a repeat press while it starts is refused by the latch.
        if player.currentItem == nil, currentItem == nil, let head = nextUpcomingItem {
            if isAdvancingQueue {
                logger.info("Play with nothing current — \(head.title) is already starting")
            } else {
                logger.info("Play with nothing current — starting the head of Up Next: \(head.title)")
                startQueueTransition(head, autoPlay: true, reactivate: false, name: "PlayFromUpNext")
            }
            return
        }

        startPlayerAtCurrentRate()
        isPlaying = true
    }

    /// Start playback without the early-rate-drop bug.
    ///
    /// Setting `player.rate` directly on an item that is not yet `.readyToPlay`
    /// is silently dropped by AVQueuePlayer — the root cause of the auto-advance
    /// "silent stop" (and the "pause→play restarts it" symptom). Instead call
    /// `player.play()`, which AVQueuePlayer honors even before the item is ready
    /// (it defers via `automaticallyWaitsToMinimizeStalling` and starts once
    /// buffered). A non-1.0 per-episode rate is applied now if the item is
    /// already ready, otherwise deferred to the `\.status` observer via
    /// `pendingPlaybackRate`.
    private func startPlayerAtCurrentRate() {
        engineStartCount += 1
        player.play()
        guard playbackRate != 1.0 else {
            pendingPlaybackRate = nil
            return
        }
        if player.currentItem?.status == .readyToPlay {
            player.rate = playbackRate
            pendingPlaybackRate = nil
        } else {
            pendingPlaybackRate = playbackRate
        }
    }

    func pause() {
        recordMacPlaybackCommand()
        let interruptedLoad = isLoadingNewEpisode
        // A pause changes playback only when audio was playing, meant to play (a stall, a parked recovery retry, a segment
        // driver's jump) or loading. Pause pressed on an idle item (Siri, the Watch, a sleep timer outliving a manual pause, a
        // remote pause command) changes nothing: it observes nothing and keeps the frozen stamp.
        // Read before `invalidatePendingEpisodeWork()`, which ends the transition, and before the intent is dropped.
        let changesPlayback = isPlaying || playbackIsIntended || isInEpisodeTransition
        invalidatePendingEpisodeWork()
        if changesPlayback {
            stampPlaybackEvent()   // local playback-state change
        } else {
            logger.debug("Pause on an idle player — not a playback change; the clock stays at its last transition")
        }
        pendingPlaybackRate = nil   // don't let a deferred rate kick after pause
        wantsPlayback = false
        // Pausing outranks a retry that is still waiting out its backoff —
        // otherwise it wakes up seconds later and starts audio by itself.
        cancelPendingRecovery(reason: "paused")
        player.pause()
        isPlaying = false
        // Metadata already names the selected episode before a load awaits.
        // The engine can still hold its predecessor. Unload so explicit resume
        // uses the existing cold-start path for the selected episode.
        if interruptedLoad { player.removeAllItems() }
        if currentItem?.isPlaylistSegment == true { onSegmentEvent?(.paused) }
    }

    func togglePlayPause() {
        if deferPlaybackOperation({ $0.togglePlayPause() }) { return }
        if isPlaying { pause() } else { play() }
    }

    // MARK: - Clip affordances

    /// "Replay Clip": re-arm the finished clip, return to its start and play.
    func replayClip() {
        guard case .ended(let itemId, let range) = clipState, currentItem?.id == itemId else {
            logger.debug("Replay clip ignored — no finished clip for the current episode")
            return
        }
        // Armed BEFORE the seek and the play: the seek lands inside the clip, so it keeps
        // the bound, and `play()` only clears an `.ended` clip.
        clipState = .armed(itemId: itemId, range: range)
        logger.info("⟦CLIP⟧ replaying \(range.startSec)s–\(range.endSec)s")
        let start = TimeInterval(range.startSec)
        seek(to: start)
        // Written now rather than on the next tick, as `adoptRemotePosition` does, so the
        // player UI and a position push never report the old end as the playhead.
        currentPosition = start
        play()
    }

    /// "Play Full Episode": drop the clip bound and carry on from where the playhead is.
    func playFullEpisode() {
        guard clipState != .none else { return }
        clearClip(reason: "Play Full Episode")
        if !wantsPlayback { play() }
    }

    /// Called by the item `\.status` observer when the current item reaches
    /// `.readyToPlay`. Applies a deferred non-1.0 rate (which couldn't be set
    /// while the item was unready) and, as a safety net, re-kicks a stalled
    /// engine that was asked to play but is sitting at rate 0.
    ///
    /// The deferred rate is armed on behalf of a `play()` request, so it is only
    /// applied while that request still stands. Setting it unconditionally is how
    /// `isPlaying == true` could coexist with `wantsPlayback == false` — the one
    /// hole in the invariant that `pause()`/route-change/interruption all rely on,
    /// and with both of those gates reading intent, audio nothing had asked for
    /// would survive an unplugged headphone and an incoming call alike.
    ///
    /// Guarded here, at the single point of use, rather than by clearing the
    /// pending rate at every site that drops intent: `pause()` and `stop()` do
    /// clear it, but `playEpisode`'s `autoPlay: false` path and
    /// `abandonPlaybackAfterExhaustedRecovery()` both do not — and that
    /// enumeration going stale is precisely what opened the hole.
    private func handleItemReadyToPlay() {
        if let pending = pendingPlaybackRate {
            // Dropped, not retained: a rate kept back for "later" would simply
            // start audio unbidden at some future ready-to-play — the same
            // surprise moved. The next real `play()` re-arms it from
            // `playbackRate` via `startPlayerAtCurrentRate()`, so nothing is lost.
            pendingPlaybackRate = nil
            guard wantsPlayback else {
                logger.info("Dropping deferred rate \(pending) — playback is no longer wanted")
                return
            }
            player.rate = pending
        } else if wantsPlayback && isPlaying && player.rate == 0 {
            // We intended to play but the engine never started — re-kick it now
            // that the item is ready. Guards the silent stop.
            //
            // `wantsPlayback` first: `isPlaying` is a KVO mirror of `player.rate`,
            // updated asynchronously, so it lags. `playEpisode(autoPlay: false)` —
            // the cross-device now-playing handoff — drops intent and calls
            // `player.removeAllItems()`, but the mirror still reads true from the
            // previous episode until the rate observer catches up; in that window
            // this branch was a second, unguarded reader of the same hole the
            // deferred-rate branch above closes, and it started audio nobody asked
            // for on a path that runs from BGAppRefreshTask and at cold launch.
            //
            // Nothing legitimate is lost: `isPlaying = true` is only ever set by
            // `play()`, which sets `wantsPlayback = true` synchronously first, and
            // by the rate observer, which can only see a non-zero rate if a play
            // request started the engine.
            player.play()
        }
    }
    
    /// Resume the last-playing episode, loading it into AVPlayer if needed.
    /// Handles the cold-start case where restoreQueue() only restored metadata.
    func resumePlayback(authorization: AgentCommandAuthorization? = nil) async {
        do { try await awaitQueueRestoration() } catch { return }
        guard authorization?.isCurrent != false else { return }
        if currentItem?.isPlaylistSegment == true, segmentPlayInterceptor?() == true {
            logger.debug("Resume taken by the segment driver")
            return
        }
        if player.currentItem != nil {
            // Player already has content loaded — just resume
            play()
            return
        }
        
        // Cold start: currentItem was restored from UserDefaults but not loaded into AVPlayer
        guard let item = currentItem else {
            // Nothing to resume — try playing the first item in the queue. Left in Up Next for
            // the load to adopt (and, if it is abandoned by stop, to put back), like every other
            // way of starting the head.
            if let first = nextUpcomingItem {
                logger.info("resumePlayback: no current item, starting first queued: \(first.title)")
                await playEpisode(first, authorization: authorization)
            } else {
                logger.info("resumePlayback: nothing to resume — queue is empty")
            }
            return
        }
        
        // The live position, as `play()`'s own cold start reads it, never `savedCurrentPosition`:
        // that key only trails `currentPosition` (persistQueue runs on a 30 s timer while dirty or
        // playing, and on backgrounding), and a remote adopt or a pause during a load leaves it
        // behind. The load stamps this device's playback clock `now`, so a stale seed would be
        // pushed as the newest word on the episode. A zero falls back to the item's own position.
        let pos = currentPosition
        logger.info("resumePlayback: cold-starting '\(item.title)' at \(pos)s")
        await playEpisode(item, initialPosition: pos > 0 ? pos : nil, authorization: authorization)
    }
    
    func seek(to seconds: TimeInterval) {
        recordMacPlaybackCommand()
        stampPlaybackEvent()   // local playback-state change
        positionAwaitsObservation = false   // the listener chose this place: it is this launch's own
        heardAnchor = nil   // a seek is not playback, so the next tick starts a new step (the count stays)
        applySeekToClip(max(0, seconds))
        // A current item restored into the mini player (relaunch, reboot) has nothing loaded, and
        // `AVQueuePlayer.seek` on an empty queue does nothing: every seek command (Siri's skip and
        // restart, the widget's skip buttons, CarPlay, the lock screen) was a silent no-op that its
        // caller reported as done, and the next Play resumed at the old place. There is no engine
        // position to move, so move the one the cold start loads from, as `adoptRemotePosition` does,
        // and persist it so a relaunch before the next timer tick comes back here too. Not while a
        // load is in flight: that load seeks to the target it computed up front.
        if player.currentItem == nil, !isLoadingNewEpisode, let item = currentItem, !item.isPlaylistSegment {
            var target = max(0, seconds)
            if currentDuration > 0 { target = min(target, currentDuration) }
            logger.info("Seek to \(target)s on \(item.title), which is restored but not loaded — the next play starts there")
            currentPosition = target
            currentItem?.positionSeconds = Int(target)
            // Only the position moved: re-encoding the whole Up Next queue on every seek was main-thread work.
            persistCurrentItem()
            updateNowPlayingProgress()
            return
        }
        let time = CMTime(seconds: max(0, seconds), preferredTimescale: 600)
        player.seek(to: time, toleranceBefore: .zero, toleranceAfter: .zero) { @Sendable [weak self] _ in
            // The SDK block is NS_SWIFT_SENDABLE + NONISOLATED: any thread may call it. Hop, don't assume.
            performOnMainActor { [weak self] in self?.updateNowPlayingProgress() }
        }
    }
    
    func seekRelative(seconds: TimeInterval) {
        seek(to: Self.clampedSeekTarget(position: currentPosition, delta: seconds, duration: currentDuration))
    }

    /// Clamped target for a relative seek (skip-forward/back), used by
    /// `seekRelative`. Pure + static so the clamping rule is unit-tested
    /// directly: with nothing loaded, `seek(to:)` has no observable effect on
    /// a bare `AVPlayer`, so a test that drives `seekRelative` itself proves
    /// nothing about this decision.
    ///
    /// When `duration <= 0` the duration is unknown (nil `itunes:duration`,
    /// asset still loading, indefinite stream) — there is no real upper bound
    /// to clamp to, so the target is left unclamped above zero (`AVPlayer`
    /// clamps to the real end itself once duration becomes known). Clamping
    /// to a duration of 0 in that case silently seeks back to the start,
    /// which was the skip-forward-restarts-the-episode bug.
    static func clampedSeekTarget(position: TimeInterval, delta: TimeInterval, duration: TimeInterval) -> TimeInterval {
        let newPosition = position + delta
        guard duration > 0 else { return max(0, newPosition) }
        return min(max(0, newPosition), duration)
    }

    /// Adopt a playback position that originated on **another device**
    /// (the apply side of sync). Differs from `seek(to:)` in two
    /// load-bearing ways:
    ///
    /// 1. **It writes `currentPosition` explicitly.** `AVPlayer.seek` is a no-op when
    ///    no `AVPlayerItem` is loaded — an episode restored into the mini player but
    ///    never played this launch — and the periodic time observer then never fires.
    ///    `currentPosition` is what the UI renders *and* what the outbound playback
    ///    push reads, so an adopt that only seeks is invisible: the device keeps
    ///    displaying and re-asserting the stale local position. That was the whole of
    ///    one stuck-position bug (web at 36:07, iOS stuck at 13:48 re-pushing it seven times).
    ///
    /// 2. **It does not stamp a fresh local event time.** A remote adopt is not a local
    ///    playback event. Claiming `now` would make this device outrank the one that
    ///    actually produced the position, and the sync rules are explicit that a client which
    ///    re-pushes with a fresh event time "silently destroys the newer one". Passing
    ///    the server's event time keeps the ordering honest; `nil` leaves it untouched.
    func adoptRemotePosition(_ seconds: TimeInterval, eventTime: Date?) {
        recordMacPlaybackCommand()
        let target = max(0, seconds)
        // Same rule as a local seek: a position outside the clip means the clip is over,
        // and must never read as "reached tEnd" on the next tick.
        applySeekToClip(target)
        currentPosition = target
        currentItem?.positionSeconds = Int(target)
        if let eventTime {
            playbackEventTime = eventTime
            // An observation with its instant. Without one the pair is not attributable, so the playhead stays unheard.
            positionAwaitsObservation = false
        }
        // The latest thing that happened to the episode is another device's row, even after the listener acted on it
        // earlier this launch. Not while the engine plays it: this device is then the live source.
        if let current = currentItem, !isPlaying {
            adoptedAwaitingListener = AdoptedAwaitingListener(audioUrl: current.audioUrl, fromServerRow: true)
        }
        heardAnchor = nil   // another device's place is not playback here (the count stays)
        playbackObservedThisLaunch = true

        let time = CMTime(seconds: target, preferredTimescale: 600)
        player.seek(to: time, toleranceBefore: .zero, toleranceAfter: .zero) { @Sendable [weak self] _ in
            // The SDK block is NS_SWIFT_SENDABLE + NONISOLATED: any thread may call it. Hop, don't assume.
            performOnMainActor { [weak self] in self?.updateNowPlayingProgress() }
        }
    }
    
    /// The Watch's relay of a listen on it (`PlayerManager.updateProgress`): adopted like any other device's position, so the
    /// phone claims nothing for it until the listener acts here. It is not a server row, though: its position still
    /// goes out in the versionless progress row, which is how the server hears of a Watch-only listen.
    func adoptWatchRelayedPosition(_ seconds: TimeInterval, eventTime: Date?) {
        adoptRemotePosition(seconds, eventTime: eventTime)
        if let adopted = adoptedAwaitingListener, adopted.audioUrl == currentItem?.audioUrl {
            adoptedAwaitingListener = AdoptedAwaitingListener(audioUrl: adopted.audioUrl, fromServerRow: false)
        }
    }

    func setPlaybackRate(_ rate: Float) {
        playbackRate = rate
        // If a rate is still deferred (item loading), keep it in sync so the
        // .readyToPlay handler applies the latest speed, not a stale one.
        if pendingPlaybackRate != nil {
            pendingPlaybackRate = rate
        }
        if isPlaying {
            player.rate = rate
        }
        updateNowPlayingPlaybackState()
        onPlaybackRateChanged?(rate)
    }
    
    func stop() {
        queueSelectionRevision &+= 1
        recordMacPlaybackCommand()
        // A load that is still in flight is being abandoned before the listener heard any of it:
        // its episode goes back to the head of Up Next (below, once it is no longer current).
        let abandonedLoadEntry = isLoadingNewEpisode ? queueEntryHeldByLoad : nil
        queueEntryHeldByLoad = nil
        invalidatePendingEpisodeWork()
        pendingMediaDonation = nil
        // Stopping a playlist ends it, and gives the listener their own episode back
        // rather than an empty player. Report after restoring the stash so an Up Next
        // run can resume the same episode when it was playing before the clip.
        if segmentSession != nil {
            logger.info("⟦PLAYLIST⟧ stop during a playlist session — ending it")
            endSegmentSession()
            onSegmentEvent?(.sessionEnded)
            return
        }
        stampPlaybackEvent()   // local playback-state change
        positionAwaitsObservation = false   // nothing is loaded, so there is no playhead to hear
        heardSinceStart = 0   // nothing is loaded, so nothing has been heard
        heardAnchor = nil
        leftByNext = []   // with nothing loaded, Next starts from the top
        pendingPlaybackRate = nil
        wantsPlayback = false
        // Stopped means stopped — a pending retry must not resurrect playback.
        cancelPendingRecovery(reason: "stopped")
        player.pause()
        player.removeAllItems()
        audioEffects.parameters.inSilenceGap = 0   // nothing is loaded, so nothing is inside a gap
        isPlaying = false
        currentItem = nil
        currentPosition = 0
        currentDuration = 0
        observedPlaybackPosition = nil
        clearClip(reason: "playback stopped")
        clearNowPlayingInfo()
        if let entry = abandonedLoadEntry, !queue.contains(where: { $0.id == entry.id }) {
            logger.info("Stopped while \(entry.title) was loading — back at the head of Up Next")
            queue = [entry] + queue
        }
        persistQueue()
    }
    
    // MARK: - Queue Management
    
    /// Play a specific episode, resolving its URL through the redirect chain.
    /// - Parameter eventTime: when the position being loaded was OBSERVED, for a load
    ///   whose position came from ANOTHER device (a cross-device adopt). `nil` — the
    ///   default — means this is a local play request, and loading it is a local
    ///   playback-state change that stamps `now` as it always has. See the stamp site
    ///   below for why the distinction is load-bearing.
    /// - Parameter applyingServerState: `true` when this load is a **reconcile adopting another
    ///   device's now-playing episode**, not the listener choosing something. It suppresses the
    ///   leave-hook completion for the outgoing episode — see `completeIfLeavingImpliesIt`.
    /// - Parameter advanceOwner: internal; the `playEpisodeGeneration` stamp of the queue
    ///   transition that is calling. When it still owns the advance latch, this load is that
    ///   advance and leaves the latch up (see `invalidatePendingEpisodeWork`). Ordinary loads
    ///   leave it nil and, being a newer decision, lower it.
    /// - Parameter localSourcesAlreadyRefreshed: canonical passage entry only, after its
    ///   awaited source refresh and final live fence immediately before preparation.
    /// - Parameter isRecoveryRetry: internal; `true` only for the reload `scheduleRecoveryRetry` makes. That load is the
    ///   retry, not a fresh playback intent, so it keeps the outage's retry budget and marks instead of resetting them.
    /// - Parameter returnsOutgoingToUpNext: internal; Next decided the episode it leaves goes back to the top of Up Next
    ///   (`leftByNext`). Re-checked here, after the leave hook, against the live state (`episodeLeftByNext`).
    /// - Parameter keepsPlaybackRate: internal; a run's later part load keeps the rate the listener chose in it instead of
    ///   resolving the show's speed over it. Skip intro/outro and the skip intervals still resolve.
    func playEpisode(_ incomingItem: QueueItem, initialPosition: TimeInterval? = nil, preserveCurrent: Bool = false, autoPlay: Bool = true, eventTime: Date? = nil, applyingServerState: Bool = false, clip: PlaybackClipRange? = nil, advanceOwner: UInt64? = nil, localSourcesAlreadyRefreshed: Bool = false, returnsOutgoingToUpNext: Bool = false, listenerSelectionOwner: UInt64? = nil, requiringSelectionRevision: UInt64? = nil, isRecoveryRetry: Bool = false, keepsPlaybackRate: Bool = false, authorization: AgentCommandAuthorization? = nil) async {
        guard !Task.isCancelled, authorization?.isCurrent != false else { return }
        recordMacPlaybackCommand()
        #if os(macOS)
        let loadCommandRevision = macPlaybackCommandRevision
        #endif
        if let requiringSelectionRevision, queueSelectionRevision != requiringSelectionRevision {
            logger.info("Episode load rejected a superseded current-selection decision")
            return
        }
        guard !applyingServerState || !hasPendingListenerEpisodeSelection else {
            logger.info("Server episode load deferred for a pending listener selection")
            return
        }
        let reservedListenerSelection = listenerSelectionOwner == nil ? nil : listenerSelection
        if let listenerSelectionOwner {
            guard ownsListenerEpisodeSelection(listenerSelectionOwner) else {
                logger.info("Episode load rejected a superseded listener selection")
                return
            }
            // Detach before the ordinary generation invalidation, then transfer the same
            // task's cancellation into its new load generation below. A superseding load
            // must cancel this request, including when the source is exactly the same.
            listenerSelection = nil
        }
        // A clip row is never an enclosure to load: its episode fields name the source episode. It goes to the router, which
        // is told whether the listener chose it (`preserveCurrent`, how every row play is called) or the queue arrived at it.
        // Before the stash drop below, so a tapped row during a screen run keeps the listener's episode set aside. Nothing
        // else in this function runs for a clip row.
        if incomingItem.isClipRow {
            guard let router = clipRowRouter else {
                logger.notice("⟦CLIPROW⟧ \(incomingItem.id) — no router, skipping")
                return
            }
            queueSelectionRevision &+= 1
            let entry: ClipRowEntry = preserveCurrent ? .tapped : .automatic(autoPlay: autoPlay)
            // Next onto a clip row leaves the episode as Next onto an episode does, at the top above the run,
            // before the run hands it over. It is still current until the clip loads (the same brief double listing as a tap).
            if returnsOutgoingToUpNext, let left = episodeLeftByNext(for: incomingItem) {
                queue = [left] + queue.filter { $0.id != left.id }
                markLeftByNext(left)
            }
            logger.notice("⟦CLIPROW⟧ \(incomingItem.id) — routed (\(String(describing: entry)))")
            router(incomingItem, entry)
            return
        }
        queueSelectionRevision &+= 1
        let preserveColdCurrent = preserveCurrent && currentItem == nil && queueRestorationState != .ready
        coldPreservingSelection = nil
        var item = incomingItem
        // Read before `currentItem` changes: a reload of the loaded episode (the cold start, stream recovery) keeps whether its
        // playhead was heard, and a load of another episode starts from a saved place nobody has heard yet.
        let reloadsLoadedEpisode = currentItem.map { matchesEpisodeSource($0, incomingItem) } ?? false
        logger.info("Playing episode: \(item.title)")
        // The listener chose an ordinary episode — a list, CarPlay, Siri: the playlist is
        // over. Reported before anything changes, while the moment's position is readable.
        // The set-aside episode is dropped: the listener has moved on from it too.
        if segmentSession != nil, !item.isPlaylistSegment {
            segmentSession = nil
            logger.info("⟦PLAYLIST⟧ \(item.title) started — the playlist session is over")
            onSegmentEvent?(.sessionReplaced(byItemId: item.id))
        }
        // Claim this load. Everything after a suspension point below is gated on
        // still holding the claim — see `playEpisodeGeneration`. Bumped before the
        // first line that mutates shared state, so the *newest* call always wins
        // and an older one can only ever bow out.
        //
        // The one thing it must not lower is the latch of the advance that called us:
        // `isAdvancingQueue` is what keeps a second skip, Mark Played or Skip Outro out for the
        // whole load (session activation, the up-to-5 s URL resolve, the seek), and clearing it
        // here opened every one of those guards while `currentItem` already named the incoming
        // episode.
        let continuesAdvance = advanceOwner != nil && advanceOwner == advancingQueueOwner && isAdvancingQueue
        // A load of ANOTHER episode that is still in flight when this call replaces it (read
        // before the invalidation below lowers the flag): the listener never heard that episode,
        // and unless this call re-queues its predecessor itself (`preserveCurrent`) it goes back
        // to the head of Up Next as this load adopts its own episode. A skip invalidates the
        // load before it gets here, so a skipped episode is not put back.
        let replacedLoadEntry = isLoadingNewEpisode && !preserveCurrent && queueEntryHeldByLoad.map { !matchesEpisodeSource($0, item) } == true
            ? queueEntryHeldByLoad : nil
        invalidatePendingEpisodeWork(keepingAdvance: continuesAdvance)
        pendingMediaDonation = nil
        // A load for a different episode replaces the previous one outright: whatever the
        // previous load took out of Up Next is now an ordinary former current episode.
        if let held = queueEntryHeldByLoad, !matchesEpisodeSource(held, item) { queueEntryHeldByLoad = nil }
        let generation = playEpisodeGeneration
        if let reservedListenerSelection {
            listenerSelection = (reservedListenerSelection.generation, reservedListenerSelection.cancel, generation)
        }
        // Whatever the engine holds now is the outgoing episode's. Until this load inserts
        // its own item, nothing the player reports belongs to `item` (`activePlayerItem`).
        activePlayerItem = nil
        // A pending stream-recovery retry holds failure-time state; starting an
        // episode supersedes it. Cancel BEFORE the first await, so it cannot
        // fire while this load is still in flight. (When the retry is itself the
        // caller it has already released the handle, so this cannot self-cancel
        // — it just clears `isRecovering`, which is correct: recovery is over.)
        cancelPendingRecovery(reason: "playing \(item.title)")
        wantsPlayback = autoPlay

        // Raised HERE rather than after the awaits below: the window this flag exists to
        // describe opens now, and the callers that defer to it (`PlayerManager.syncProgress`,
        // the now-playing reconciler) were reading `false` for the whole of it — long enough
        // for a routine sync to mistake a loading episode for an idle one and reconcile a
        // different episode over the top of it.
        isLoadingNewEpisode = true
        isLoadingNewEpisodeOwner = generation
        @MainActor func ownsLoad() -> Bool {
            #if os(macOS)
            if item.localAudioResolutionPolicy == .verifiedSource,
               macPlaybackCommandRevision != loadCommandRevision { return false }
            #endif
            // Deliberately not fenced on Up Next: a load belongs to the decision that started it. A
            // queue edit that changes the head (Play Next, a Pro pull, a drag to the top) is not a
            // newer decision about what is playing, and failing this check with the generation
            // unchanged ran the superseded-load cleanup below: intent dropped, engine emptied.
            return playEpisodeGeneration == generation && !Task.isCancelled && authorization?.isCurrent != false
                && (!autoPlay || wantsPlayback)
        }
        defer {
            if isLoadingNewEpisodeOwner == generation {
                isLoadingNewEpisode = false
                isLoadingNewEpisodeOwner = nil
                isBuffering = false
                // A cancelled or removed queued load must not be re-kicked by
                // a late ready observer. Keep its selection resumable.
                wantsPlayback = false
                pendingPlaybackRate = nil
                player.pause()
                isPlaying = false
                player.removeAllItems()
            }
        }

        // Hand over the episode being left while its live position still exists. Every
        // path into a new episode comes through here, so this is the one place that can
        // see both sides of the switch. After the claim above, so a load that is about
        // to be superseded cannot hand over on behalf of the one that supersedes it.
        //
        // A playlist moment on either side is not an episode being left: entering a playlist
        // sets the episode aside (`beginSegmentSession`), and a moment has no position or
        // completion of its own to hand over.
        if let outgoing = currentItem, !matchesEpisodeSource(outgoing, item),
           !outgoing.isPlaylistSegment, !item.isPlaylistSegment {
            onItemWillChange?(outgoing)
            completeIfLeavingImpliesIt(outgoing, applyingServerState: applyingServerState)
        }
        // After the leave hook, which reads the OUTGOING episode's clip state. A playlist
        // moment carries its own bound: the clip bound, ending in a hand-off.
        updateClipForLoad(of: item.id, clip: clip ?? item.segmentRange)
        isBuffering = true
        errorMessage = nil

        // Preserve the currently playing item by moving it to the top of Up Next
        // Guard: don't re-queue episodes that have been marked as played
        if preserveCurrent, let previous = currentItem, !matchesEpisodeSource(previous, item), !previous.isPlayed,
           !previous.isPlaylistSegment {
            logger.info("Preserving current item in queue: \(previous.title)")
            // Remove any existing instances first to prevent duplicates
            // (can occur from sync, restore, or rapid successive plays)
            queue.removeAll { matchesEpisodeSource($0, previous) }
            queue.insert(previous, at: 0)
        }
        // The episode this Next leaves at the top of Up Next, read while `currentPosition` is still its playhead. It goes
        // back in the same write that takes the incoming episode out (`takeOutOfUpNext`), once it is no longer current.
        let leftByThisNext = returnsOutgoingToUpNext && !preserveCurrent ? episodeLeftByNext(for: item) : nil

        // ── Re-resolve per-podcast settings BEFORE the first Now Playing write.
        // The resolver is a synchronous query, so hoisting it above the player
        // work is safe, and it lets the seeded position below fold in skip-intro.
        // QueueItem values may be stale if settings changed after the episode
        // was queued, or if the item came from server sync / queue restore.
        if let resolver = settingsResolver {
            let resolved = resolver(item)
            skipIntroSeconds = resolved.skipIntro
            skipOutroSeconds = resolved.skipOutro
            if !keepsPlaybackRate { playbackRate = resolved.speed }
            updateRemoteCommandIntervals(forward: resolved.skipForward, backward: resolved.skipBackward)
        } else {
            // No resolver (e.g., unit tests, standalone AudioManager)
            // — fall back to QueueItem values as before
            skipIntroSeconds = item.skipIntroSeconds
            skipOutroSeconds = item.skipOutroSeconds
            if !keepsPlaybackRate { playbackRate = item.playbackSpeed }
        }

        // ── Compute the seek target now: saved position folded with skip-intro.
        // Known before the player is touched, so CarPlay/lock screen can show
        // the true resume position immediately instead of the previous
        // episode's position (or 0).
        let targetPosition = Self.loadTargetPosition(
            initialPosition: initialPosition,
            savedPositionSeconds: item.positionSeconds,
            skipIntroSeconds: skipIntroSeconds,
            // Also a same-episode reload while the clip is armed (stream recovery):
            // its position is inside the clip and must not be pushed past the intro.
            startsAClip: clipState.isArmed(for: item.id)
        )

        // ── Immediately populate Now Playing so CarPlay/lock screen shows
        // episode info while buffering, not a blank music note. Seed elapsed/
        // duration from the queue item: offline the AVAsset never loads, so
        // the player can never supply them. The duration KVO overwrites the
        // feed value with the authoritative one once the asset loads. ──
        // Clear the leave-hook marker as the new item takes over: it describes ONE
        // transition. Keyed on the id and never cleared, it would silently swallow the
        // second finish of an episode a listener came back to and played again.
        completionFiredItemId = nil
        // Position and duration BEFORE `currentItem`: assigning it runs the feed-privacy pass,
        // which persists the queue synchronously from the live `currentPosition`. In the other
        // order that pass wrote the INCOMING episode with the OUTGOING episode's position (and
        // republished Now Playing with the outgoing duration), so a kill during the load
        // relaunched it at that offset.
        currentPosition = targetPosition
        currentDuration = TimeInterval(item.durationSeconds ?? 0)
        // Another episode starting, or a tap play of the loaded one (every tap site passes `preserveCurrent`), is a start.
        // A reload of the loaded episode (the cold start, stream recovery, a reset) is the same listen and keeps the count; a
        // playlist segment neither counts nor resets it. Before `currentItem`, whose privacy pass may persist the count.
        if !item.isPlaylistSegment, !reloadsLoadedEpisode || (preserveCurrent && !applyingServerState) {
            heardSinceStart = 0
        }
        heardAnchor = nil
        currentItem = item
        if preserveColdCurrent { coldPreservingSelection = queueSelectionRevision }
        // The listener played an episode that is not in Up Next (a library pick, a tap of the loaded episode), so Next
        // starts from the top again. Not a reload of the loaded episode, nor another device's episode or position.
        if !leftByNext.isEmpty, !item.isPlaylistSegment, !applyingServerState, eventTime == nil,
           !reloadsLoadedEpisode || preserveCurrent, !queue.contains(where: { $0.id == item.id }) {
            logger.info("⟦NEXT⟧ \(item.title) was played from outside Up Next — no row is left by Next any more")
            leftByNext = []
        }
        // The episode is the current one from here on, so it is no longer upcoming. Taken out
        // at adoption, not after the load: held in Up Next through session activation, the URL
        // resolve and the seek (or for good, if the load never completes) it was both
        // `currentItem` and `queue[0]`, so a push, CarPlay, the Watch and Next all saw it twice.
        takeOutOfUpNext(item, restoring: replacedLoadEntry, returningLeft: leftByThisNext)
        // Loading a new episode is a local playback-state change — but
        // ONLY when the position being loaded is this device's own. On a cross-device
        // adopt the position was observed elsewhere, at `eventTime`; minting a fresh
        // local instant here re-brands another device's observation as ours, and this
        // device's next push then outranks the device that actually produced it.
        // The sync rules are explicit that a client re-pushing under a fresh event
        // time "silently destroys the newer one". This is the same rule
        // `adoptRemotePosition` already follows for a same-episode adopt; the
        // different-episode adopt reached `playEpisode` instead and was left behind.
        // A recovery retry's reload is the same listen, not an act here or anywhere: the playback clock, the unheard
        // flag and the adopt-only marker keep the values the original load or the listener gave them.
        if !isRecoveryRetry {
            if let eventTime {
                playbackEventTime = eventTime
                playbackObservedThisLaunch = true
                positionAwaitsObservation = false
            } else {
                stampPlaybackEvent()
                // The load is the listener's act, but the place it loads is a snapshot until the engine plays it.
                if !reloadsLoadedEpisode { positionAwaitsObservation = true }
            }
            // A load of another device's row (Case 0, Case 2, the current-playback read, the login restore) is that device's state, not an act here.
            // After the stamp above, which a row with no stamp still takes.
            if applyingServerState {
                adoptedAwaitingListener = AdoptedAwaitingListener(audioUrl: item.audioUrl, fromServerRow: true)
            }
        }
        updateNowPlayingInfo(for: item)
        if autoPlay, !applyingServerState { requestMediaDonation(playGeneration: generation) }

        #if os(iOS)
        // Claim the now-playing slot BEFORE any await, but ONLY when we intend
        // to play (autoPlay). CPNowPlayingTemplate only renders our metadata
        // once the system recognizes us as the now-playing source, which needs
        // an active audio session; play() also activates it, but that runs
        // after the seek await — too late if loading stalls offline.
        //
        // The autoPlay:false path is the cross-device now-playing handoff
        // (PlayerManager.reconcileNowPlaying): it loads the server's episode
        // PAUSED and must NOT grab the audio session or start audio (doing so
        // reintroduces the play()→pause() flicker + FigFilePlayer err=-12864 on
        // the not-yet-ready item). It stays paused until the user hits play,
        // and play() claims the session then. So gate this claim on autoPlay.
        if autoPlay {
            // Awaited, not fire-and-forget: the claim must be complete before the
            // seek below, which is what "before any await" above is protecting.
            // Awaiting the activation itself preserves that ordering — it finishes
            // first — while still running the slow call off the main actor.
            await sessionActivator.activate()
            guard ownsLoad() else {
                logger.info("Load of \(item.title) was superseded during session activation")
                return
            }
            logger.info("⟦NOWPLAYING⟧ claimed session: \(item.title) @ \(targetPosition)s / \(self.currentDuration)s")
        }
        #endif

        // Canonical passage preparation already awaited this refresh before its final
        // live request fence. Keep that preparation and this claim in one actor turn.
        if item.localAudioResolutionPolicy == .verifiedSource, !localSourcesAlreadyRefreshed {
            await refreshLocalAudioSources?()
            guard ownsLoad() else {
                logger.info("Verified episode load superseded while refreshing its source")
                return
            }
        }

        // ── Resolve audio URL: prefer local download, fall back to remote streaming ──
        let playbackUrl: URL
        // Which credentials — if any — may be attached to `playbackUrl`.
        //
        // Decided in the streaming branch below, where the pre-resolution URL is
        // still in scope, because the resolved URL is chosen by the *server*: the
        // whole point of resolution is to follow a redirect chain to wherever it
        // ends. A downloaded episode leaves this nil, matching the `options: nil`
        // the local branch has always produced.
        var playbackAuthHeaders: [String: String]? = nil

        // Local-first must be robust. `item.localFileUrl` is only a point-in-time
        // snapshot captured when the item was enqueued/restored; it's frequently
        // nil even when the episode IS downloaded (queued before the download
        // finished, injected by sync, or downloaded after the one-shot launch
        // rehydration). So when the snapshot is missing/stale, do a LIVE lookup
        // against the download store (the same resolver stream recovery uses).
        // Streaming a file that's already on disk just stalls AVPlayer when
        // offline — the "won't auto-advance in airplane mode" bug.
        var localFile = item.localFileUrl
        if item.localAudioResolutionPolicy == .verifiedSource {
            // The synchronous resolver consumes only the checked immutable proof.
            // An attached path is never authority, and a missing proof never tries GUID lookup.
            localFile = localFileResolver?(item)
            item.localFileUrl = localFile
            currentItem?.localFileUrl = localFile
        } else {
            // A cold start before the download store's repair has finished has no resolver yet, so
            // this one-shot decision would stream an episode that is on disk (and park on a stream
            // that cannot load, offline). Wait for the resolver, but only for an item KNOWN to be
            // downloaded and only up to `localResolverWaitSeconds`; everything else streams at once.
            if item.knownDownloaded, localFileResolver == nil, !Self.fileExists(localFile) {
                logger.info("\(item.title) is a known download but the download store is not ready — waiting up to \(Self.localResolverWaitSeconds)s")
                await awaitLocalFileResolver()
                guard ownsLoad() else {
                    logger.info("Load of \(item.title) was superseded while waiting for the download store")
                    return
                }
            }
            if !Self.fileExists(localFile), let resolved = localFileResolver?(item), Self.fileExists(resolved) {
                localFile = resolved
            }
        }

        if let localFile, item.localAudioResolutionPolicy == .verifiedSource
            || FileManager.default.fileExists(atPath: localFile.path) {
            // Downloaded episode: play from disk (no network needed, instant start)
            logger.info("Using local download: \(localFile.lastPathComponent)")
            playbackUrl = localFile
            // Back-fill the resolved path so persistence + recovery stay consistent.
            currentItem?.localFileUrl = localFile
        } else {
            // Reader/caption timing must describe the bytes selected for this load,
            // not an attached stale path or a download completed during streaming.
            item.localFileUrl = nil
            currentItem?.localFileUrl = nil
            // The resolver exists and found no file: that is an authoritative "not downloaded", so
            // the next cold start must not wait for this item (see `QueueItem.knownDownloaded`).
            if item.localAudioResolutionPolicy == .legacyGUID, localFileResolver != nil, item.knownDownloaded {
                item.knownDownloaded = false
                currentItem?.knownDownloaded = false
            }
            // ── Re-attach protected-feed credentials before the URL is used. ──
            // `QueueItem.authHeaders` is deliberately excluded from `CodingKeys`
            // — credentials must never be persisted next to the queue — so every
            // item that came back from `restoreQueue()` or a Pro queue-sync
            // rebuild arrives with nil headers even when its feed needs Basic
            // auth. Nothing re-populated them, so those episodes streamed
            // unauthenticated.
            //
            // This sits INSIDE the streaming branch on purpose: a downloaded
            // episode's asset is built with `options: nil` (the `!isLocalFile`
            // gate below), so a header resolved for it would be discarded — and
            // the Keychain lookup runs on a worker.
            //
            // Write the result onto BOTH the local `item` — which the URL
            // resolve and the AVURLAsset options below read, including on the
            // offline path that skips resolution entirely — and `currentItem`,
            // which was assigned before this point and is what non-playback
            // readers (e.g. embedded chapter extraction) see. Same shape as the
            // `currentItem?.localFileUrl` back-fill above.
            //
            // The enqueue-time snapshot stays the fast path.
            if item.authHeaders == nil {
                var stable = false
                for _ in 0..<2 {
                    let revision = feedCredentialRevisions[item.podcastUrl, default: 0]
                    let mutation = KeychainHelper.feedMutationSnapshot(forPodcastUrl: item.podcastUrl)
                    let header = await authHeaderResolver(item.podcastUrl)
                    guard ownsLoad() else { return }
                    guard feedCredentialRevisions[item.podcastUrl, default: 0] == revision else { continue }
                    // This local-value commit is the linearization point against a
                    // credential write. Never invoke observable state under the lock.
                    stable = KeychainHelper.commitIfFeedMutationUnchanged(
                        forPodcastUrl: item.podcastUrl, since: mutation
                    ) {
                        if let header { item.authHeaders = ["Authorization": header] }
                    }
                    if stable { break }
                }
                guard stable else {
                    // The engine can still hold the outgoing item. Remove it while
                    // keeping the selected episode and playback intent for recovery.
                    player.pause()
                    player.removeAllItems()
                    isPlaying = false
                    isLoadingNewEpisode = false
                    isLoadingNewEpisodeOwner = nil
                    handlePlaybackError(NSError(domain: "AudioManager", code: -2, userInfo: [
                        NSLocalizedDescriptionKey: "Feed credentials changed during playback preparation"
                    ]))
                    return
                }
                if item.authHeaders != nil {
                    currentItem?.authHeaders = item.authHeaders
                    logger.info("Re-attached protected-feed auth header for \(item.title)")
                } else {
                    logger.debug("No stored feed credentials for \(item.podcastUrl) — streaming unauthenticated")
                }
            }

            // ── P3: Privacy Preserving Playback — strip tracking/DAI prefixes ──
            var streamUrl = item.audioUrl
            // Never for a playlist moment: `episode.playbackUrl` is fetched VERBATIM — URL
            // pinning is the DAI mitigation.
            if item.privacyMode, !item.isPlaylistSegment {
                let result = TrackingURLStripper.strip(item.audioUrl)
                if result.wasModified {
                    logger.info("P3: stripped [\(result.trackersRemoved.joined(separator: ", "))] → \(result.url)")
                }
                streamUrl = result.url
            }

            // ── A feed's login goes to its own host, or to an audio host that asks for it ──
            // Audio served from anywhere else (a hosting provider, a CDN, a tracking prefix) gets the
            // login only if one unauthenticated probe finds that host answering 401. Only what is sent
            // is gated: `item.authHeaders` and `currentItem?.authHeaders` keep the login, because other
            // readers, and recovery's retry, take them to mean "this feed has a login".
            let hasLogin = item.authHeaders?.isEmpty == false
            let route = StreamLoginPolicy.route(feedURL: item.podcastUrl, audioURL: streamUrl)
            var sendsLogin = hasLogin
            var probedUrl: String? = nil
            // Why another host did not get the login, for the log below: a reason word, never a URL.
            var loginWithheldReason: String? = nil
            if hasLogin && route == .otherHost {
                if let monitor = networkMonitor, !monitor.isConnected {
                    sendsLogin = false
                    loginWithheldReason = "offline"
                } else {
                    let target = StreamLoginPolicy.target(after: await loginProbe(streamUrl), audioURL: streamUrl)
                    // The probe can park here for up to its 5s timeout; same reasoning as the guard
                    // after `resolveUrl` below.
                    guard ownsLoad() else {
                        logger.info("Load of \(item.title) was superseded during the login probe — leaving the current episode alone")
                        return
                    }
                    sendsLogin = target.sendsLogin
                    if target.isResolved { probedUrl = target.url }
                    if !target.sendsLogin { loginWithheldReason = target.isResolved ? "open" : "unknown" }
                }
            }

            // When offline, skip URL resolution entirely (the HEAD request
            // would just timeout after 5s). Use the raw/stripped URL and let
            // AVPlayer's error handling trigger stream recovery.
            let resolvedUrl: String
            if let probedUrl {
                // The probe already followed an open chain to its end.
                resolvedUrl = probedUrl
            } else if let monitor = networkMonitor, !monitor.isConnected {
                resolvedUrl = streamUrl
                logger.info("Offline: skipping URL resolution, using raw URL")
            } else {
                resolvedUrl = await urlResolver.resolveUrl(streamUrl, headers: sendsLogin ? item.authHeaders : nil)
                // Resolution can park here for up to 5s (the HEAD timeout). If the
                // user started a different episode meanwhile, that episode now owns
                // the engine, the audio session, `isBuffering` and `errorMessage`.
                // Bail before ANY of them is touched — including the invalid-URL
                // bail just below, which would paint this load's failure over the
                // episode the user is actually listening to.
                guard ownsLoad() else {
                    logger.info("Load of \(item.title) was superseded during URL resolution — leaving the current episode alone")
                    return
                }
            }
            guard let remoteUrl = URL(string: resolvedUrl) else {
                // No claim re-check needed here: the guard above returns on a superseded
                // load, and nothing between it and this line suspends — so a load that
                // reaches this bail still owns `isBuffering` / `isLoadingNewEpisode` and
                // the user-visible error, and is clearing only its own state.
                errorMessage = PlaybackErrorCopy.invalidURL
                return
            }
            playbackUrl = remoteUrl

            // `URLResolver` already refused to send these credentials past a
            // cross-host or downgraded hop — and then handed back the URL at the
            // far end of exactly that chain. Attaching the header here would undo
            // the strip one statement later, which is what shipped: podcast audio
            // redirects across hosts by design (the resolver's own doc gives
            // `pscrb.fm → mgln.ai → swap.fm → art19 → CDN`), so a protected feed
            // offered its Basic password to every tracking hop on the way.
            //
            // The origin is `streamUrl`, not `item.audioUrl`: it is the URL that
            // was actually authenticated, and it matches `task.originalRequest?.url`
            // — the origin `RedirectTracker` compares against — so both sides of
            // this decision use the same reference point.
            if sendsLogin && RedirectAuthPolicy.allowsAuthHeader(from: URL(string: streamUrl), to: remoteUrl) {
                playbackAuthHeaders = item.authHeaders
            } else if let loginWithheldReason {
                logger.info("Audio for \(item.title) is on another host that did not ask for the feed's login (\(loginWithheldReason, privacy: .public)) — streaming it without the login")
            } else if hasLogin {
                logger.info("Redirect left the feed's host — streaming \(item.title) unauthenticated rather than sending its credentials on")
            }
        }

        // A newer load claimed the player while this one was resolving its redirect chain.
        // Bail before touching anything it owns — and specifically before
        // `observePlayerItem`, which invalidates the existing observers, so continuing here
        // would strip buffer/status/error observation off the item that is actually
        // playing and attach it to one that never gets inserted.
        guard ownsLoad() else {
            logger.info("Dropped superseded episode load: \(item.title)")
            return
        }

        // Create the AVPlayerItem with auth headers if needed (only for remote URLs)
        let isLocalFile = playbackUrl.isFileURL
        let asset = assetFactory(playbackUrl, isLocalFile ? nil : playbackAuthHeaders)
        let playerItem = AVPlayerItem(asset: asset)

        // Chosen deliberately, on its own merits — NOT as a side effect of the
        // Trim Silence toggle, which is what it used to be. Time-domain
        // is the better fit for spoken word at the rates this app offers: it is
        // cheaper and has fewer artefacts on speech than spectral, which earns
        // its cost on music.
        playerItem.audioTimePitchAlgorithm = .timeDomain

        // For remote URLs, reduce the preferred buffer before playback starts.
        // The default can be very high on constrained networks, causing long stalls
        // before first audio. 10s is enough for spoken audio to begin playing.
        if !isLocalFile {
            playerItem.preferredForwardBufferDuration = 10
        }

        // Attach the effects tap — only when an effect is actually on. An
        // audioMix carrying a tap makes the phone render the audio, which over
        // buffered AirPlay 2 (`.longFormAudio`) is a known silent-audio
        // hazard, and with every effect off it buys nothing; a mid-episode
        // toggle attaches it lazily (see the effect property observers).
        // Still done here, where the item is built, so an enabled effect
        // survives auto-advance — the placebo's real bug was applying once to
        // `player.currentItem` and then silently lapsing at the next episode.
        effectsTapAttachedItemID = nil
        if anyAudioEffectEnabled {
            requestEffectsTapAttach(to: playerItem, asset: asset)
        }

        // Set up item-level observers
        observePlayerItem(playerItem)

        // Replace current queue with this item
        player.removeAllItems()
        // The outgoing item's tap can no longer publish, and a gap it ended inside must not speed up this one.
        audioEffects.parameters.inSilenceGap = 0
        player.insert(playerItem, after: nil)
        activePlayerItem = playerItem
        endOfActiveItemHandled = false

        // NOTE: currentPosition/currentDuration were seeded above from the
        // queue item — do NOT reset them to 0 here; offline they are the only
        // values CarPlay/lock screen will ever get. (Stale-previous-episode
        // leakage is prevented by the seeding, and the time observer ignores
        // the player clock until the item is readyToPlay.)
        // Reset for every load except the recovery retry's own reload (`isRecoveryRetry`):
        // that load IS the retry, and a failure delivered inside its seek window below must
        // find the outage's spent budget, not a fresh one. Gating on `isRecovering` instead
        // looks equivalent and is not: a user who starts a different episode while a recovery
        // is in flight would have that episode inherit the dead stream's spent budget and go
        // terminal on its first hiccup. That load is not a retry, so it resets here.
        if !isRecoveryRetry {
            recoveryAttempts = 0
            // Positions are per-episode, so a mark left over from another episode's
            // outage would compare two unrelated timelines.
            lastFailurePosition = nil
            // Same reason, other side of the comparison: nothing has played on THIS
            // item yet, and the previous item's observed clock is not evidence about it.
            // A retry reloads the SAME item, so audio the engine already produced on it
            // still counts.
            observedPlaybackPosition = nil
        }
        heardAnchor = nil   // the seek below is not playback

        // Seek to the precomputed target (saved position folded with skip-intro).
        if targetPosition > 0 {
            let time = CMTime(seconds: targetPosition, preferredTimescale: 600)
            await player.seek(to: time, toleranceBefore: .zero, toleranceAfter: .zero)
            #if DEBUG
            // Test seam: the seek window is the only interleave that cannot be
            // staged from outside — a real `await player.seek` resumes whenever
            // AVFoundation feels like it. `nil` in production, and a nil optional
            // call is not a suspension point.
            if let hook = testableSeekWindowHook { await hook() }
            #endif
            // The second suspension point, and the one that would otherwise start
            // audio for the wrong episode: everything below is `play()`, the
            // Now Playing write and `onItemChanged`. A newer load has already
            // replaced this item in the player, so there is nothing here left to
            // finish — leave the engine, the intent flags and `isRecovering` to
            // whoever owns them now.
            guard ownsLoad() else {
                logger.info("Load of \(item.title) was superseded during its seek — not starting audio for it")
                return
            }
        }

        guard ownsLoad() else { return }
        // Already out of Up Next since adoption. Only a queue write that landed during the
        // load can have put it back (a Pro pull of a server queue that still lists it); one
        // more guarded removal keeps the finished load honest without a write when clean.
        if queue.contains(where: { $0.id == item.id }) {
            queue = queue.filter { $0.id != item.id }
        }
        queueEntryHeldByLoad = nil

        // Begin playback — unless the caller wants a paused load (e.g. the
        // cross-device now-playing handoff, which loads the server's episode at
        // its position but must NOT start audio or grab the audio session).
        // Skipping play() here avoids the old play()→immediate-pause() flicker
        // and its FigFilePlayer error on the not-yet-ready item.
        //
        // `wantsPlayback` as well as `autoPlay`: a Play that lands while a paused load is still
        // resolving is recorded by `play()` but not acted on (it must not start the engine
        // while it holds the outgoing item), so the load acts on it here.
        if autoPlay || wantsPlayback {
            play()
        }
        isLoadingNewEpisode = false
        isLoadingNewEpisodeOwner = nil
        // Refresh Now Playing with final position/duration after seek
        updateNowPlayingInfo(for: item)
        onItemChanged?(item)
        persistQueue()
    }
    
    /// A GUID identifies an episode within its feed, not within the whole library.
    private func matchesEpisodeSource(_ lhs: QueueItem, _ rhs: QueueItem) -> Bool {
        lhs.id == rhs.id && lhs.podcastUrl == rhs.podcastUrl
    }

    /// Takes the episode a load has just adopted out of Up Next, remembering the entry so that
    /// `stop()` can put it back if the load is abandoned (see `queueEntryHeldByLoad`).
    ///
    /// - Parameter abandoned: the entry of a load this one replaced while it was still in flight
    ///   (see `playEpisode`); it goes back to the head in the same write, after `currentItem`
    ///   has moved on, so no observer sees an episode as both current and upcoming.
    /// - Parameter left: the episode this Next leaves (`leftByNext`): at the very top, in the same write, and marked.
    private func takeOutOfUpNext(_ item: QueueItem, restoring abandoned: QueueItem?, returningLeft left: QueueItem? = nil) {
        let entry = queue.first(where: { matchesEpisodeSource($0, item) })
        var upcoming = queue.filter { !matchesEpisodeSource($0, item) }
        if let abandoned, !matchesEpisodeSource(abandoned, item), !upcoming.contains(where: { matchesEpisodeSource($0, abandoned) }) {
            logger.info("\(abandoned.title) was replaced before it played — back at the head of Up Next")
            upcoming.insert(abandoned, at: 0)
        }
        if let left {
            upcoming.removeAll { matchesEpisodeSource($0, left) }
            upcoming.insert(left, at: 0)
        }
        // Kept as is when the episode was not in Up Next: a reload of the same episode (recovery,
        // a media-services reset) is still the load that took it out.
        if let entry { queueEntryHeldByLoad = entry }
        if upcoming != queue { queue = upcoming }
        if let left { markLeftByNext(left) }
    }

    /// The episode Next leaves for `incoming`, as it goes back to the top of Up Next, or nil when Next drops it: the loaded
    /// episode, when it is another episode than `incoming`, not a playlist moment, not played, and not completed by this advance
    /// (past the bar, mark-played, Skip Outro), at its live playhead. Called before `currentPosition` moves to the incoming one.
    private func episodeLeftByNext(for incoming: QueueItem) -> QueueItem? {
        guard var left = currentItem, left.id != incoming.id, !left.isPlaylistSegment, !left.isPlayed,
              completionFiredItemId != left.id else { return nil }
        if currentPosition.isFinite { left.positionSeconds = Int(max(0, currentPosition)) }
        return left
    }

    /// Marks an episode Next has just put back at the top of Up Next, and tells the owner, after the local move.
    private func markLeftByNext(_ left: QueueItem) {
        leftByNext.insert(left.id)
        logger.info("⟦NEXT⟧ \(left.title) waits at the top of Up Next at \(left.positionSeconds)s — Next passes it")
        onEpisodeLeftByNext?(left)
    }

    /// Where a load starts: the requested position, else the saved one, folded with
    /// skip-intro. Pure so the rule is tested directly — a test cannot reach it through
    /// `playEpisode` without an `await player.seek` on an asset that never loads.
    nonisolated static func loadTargetPosition(
        initialPosition: TimeInterval?,
        savedPositionSeconds: Int,
        skipIntroSeconds: Int,
        startsAClip: Bool
    ) -> TimeInterval {
        var target = initialPosition ?? Double(savedPositionSeconds)
        // A clip starts where the sharer put it, even inside the intro: Skip Intro skips
        // content nobody chose, and a clip is content somebody chose.
        if !startsAClip, skipIntroSeconds > 0, target < Double(skipIntroSeconds) {
            target = Double(skipIntroSeconds)
        }
        return target
    }

    /// Replace the entire upcoming queue.
    func loadQueue(_ items: [QueueItem], startPlaying: Bool = false, initialPosition: TimeInterval? = nil) async {
        // Register the replacement before suspending, alongside synchronous UI commands.
        replaceQueue(items)
        do { try await awaitQueueRestoration() } catch { return }
        
        if startPlaying, let first = queue.first {
            // Pop first from queue and play it
            await playEpisode(first, initialPosition: initialPosition)
        }
    }
    
    /// Add items to the end of the upcoming queue.
    func appendToQueue(_ items: [QueueItem]) {
        if deferQueueOperation({ $0.appendToQueue(items) }) { return }
        // Don't add duplicates
        let existingIds = Set(queue.map(\.id) + [currentItem?.id].compactMap { $0 })
        let newItems = items.filter { !existingIds.contains($0.id) }
        queue.append(contentsOf: newItems)
    }
    
    /// Replace the entire upcoming queue with the given items.
    /// Used by Pro sync pull to adopt the server's canonical queue state.
    func replaceQueue(_ items: [QueueItem]) {
        if deferQueueOperation({ $0.replaceQueue(items) }) { return }
        queue = items
    }

    /// Replace the upcoming queue WITHOUT reporting a membership change, so no queue push
    /// is scheduled. For removals driven by sync (episodes finished elsewhere): the server
    /// queue catches up at the next full sync, and a push here could send one account's
    /// queue version to another after an account switch. `onQueueChanged` still fires, so
    /// persistence, the Watch and CarPlay update.
    func replaceQueueWithoutMembershipChange(_ items: [QueueItem]) {
        if deferQueueOperation({ $0.replaceQueueWithoutMembershipChange(items) }) { return }
        isSuppressingMembershipChange = true
        queue = items
        isSuppressingMembershipChange = false
    }
    
    /// Insert items at the top of the upcoming queue (play next).
    func insertNext(_ items: [QueueItem]) {
        if deferQueueOperation({ $0.insertNext(items) }) { return }
        let existingIds = Set(queue.map(\.id) + [currentItem?.id].compactMap { $0 })
        let newItems = items.filter { !existingIds.contains($0.id) }
        queue.insert(contentsOf: newItems, at: 0)
    }
    
    /// Commit one validated drop against the live upcoming queue.
    @discardableResult
    func insertDroppedQueueItems(_ items: [QueueItem], before destinationID: String?) -> Bool {
        if deferQueueOperation({ _ = $0.insertDroppedQueueItems(items, before: destinationID) }) {
            return queueRestorationState == .loading
        }
        guard let result = QueueDropPlacement.result(in: queue, incoming: items,
            before: destinationID, currentID: currentItem?.id) else { return false }
        queue = result
        return true
    }

    /// Remove an item from the upcoming queue.
    func removeFromQueue(_ item: QueueItem) {
        if deferQueueOperation({ $0.removeFromQueue(item) }) { return }
        queue.removeAll { $0.matchesExactSource(item) }
    }
    
    /// Remove all items from the upcoming queue. Does not affect the currently playing item.
    func clearQueue() {
        if deferQueueOperation({ $0.clearQueue() }) { return }
        queue.removeAll()
    }
    
    /// Flag to suppress onQueueMembershipChanged during position-only updates.
    private var isSuppressingMembershipChange = false
    
    /// Update the position of a queue item by ID (used during sync merge).
    /// Does NOT fire onQueueMembershipChanged — position-only updates are not membership changes.
    func updateQueueItemPosition(id: String, positionSeconds: Int) {
        if deferQueueOperation({ $0.updateQueueItemPosition(id: id, positionSeconds: positionSeconds) }) { return }
        guard let index = queue.firstIndex(where: { $0.id == id }) else { return }
        isSuppressingMembershipChange = true
        queue[index].positionSeconds = positionSeconds
        isSuppressingMembershipChange = false
    }
    
    /// Move an existing queue item to the top (play next).
    func moveToTop(_ item: QueueItem) {
        if deferQueueOperation({ $0.moveToTop(item) }) { return }
        leftByNext.remove(item.id)   // play it next, so Next no longer passes it
        queue.removeAll { $0.id == item.id }
        queue.insert(item, at: 0)
    }
    
    /// Reorder upcoming queue items (indices are relative to the queue array).
    func moveQueueItems(from source: IndexSet, to destination: Int) {
        if deferQueueOperation({ $0.moveQueueItems(from: source, to: destination) }) { return }
        queue.move(fromOffsets: source, toOffset: destination)
    }

    /// Randomize the order of upcoming queue items.
    ///
    /// Mutates the same `private(set) var queue` that `moveQueueItems` does, so
    /// persistence and change notifications fire through the one path — never
    /// write `queue` from outside this type.
    func shuffleQueue() {
        if deferQueueOperation({ $0.shuffleQueue() }) { return }
        queue.shuffle()
    }
    
    /// The episode "Next" means: the first Up Next entry that is not the episode already
    /// loaded.
    ///
    /// Up Next is upcoming-only, so this is `queue.first`. It is not read off `queue[0]` because
    /// 26.10 left the episode being loaded in Up Next until its load finished, and an interrupted
    /// or failed load never finished: the episode stayed `currentItem` and `queue[0]`, so Next,
    /// auto-advance and a resume-after-pause all re-targeted the episode that was already there.
    /// Builds that wrote that state (and a server queue that carries the now-playing episode)
    /// can still hand us a queue that names the current episode, and "Next" must never mean it.
    ///
    /// The plain head, for the starts that begin at the top (a Play with nothing current, `resumePlayback`). Next and the
    /// end of an episode pass the rows Next left: `episodeNextWillPlay`.
    private var nextUpcomingItem: QueueItem? {
        queue.first { $0.id != currentItem?.id }
    }

    /// Skip to the next item in the upcoming queue.
    /// - Parameter autoPlay: When `false`, the next episode loads paused — no audio
    ///   session claim, no play() (see playEpisode's autoPlay contract). Used by
    ///   mark-played-while-paused so a queue advance never starts audio the user
    ///   didn't ask for. Defaults to `true`: existing skip semantics for remote
    ///   commands, skip-outro, Siri, and the watch.
    /// Advance to the next queued episode.
    ///
    /// - Parameter intent: why the queue is advancing. `handleEpisodeCompleted` marks the
    ///   episode played locally and pushes `position: totalDuration` — a claim that
    ///   propagates to every other device — so the two manual sites (the `.nextEpisode`
    ///   remote command from headphones or a car, and the player's own next button) pass
    ///   `.byPosition`, which asks `EpisodeCompletionRule` where the listener actually was.
    ///
    ///   This parameter used to be `completingCurrent: Bool`, and the manual sites passed
    ///   `false`. That was a real fix for a real bug — a skip at twelve minutes was pushing
    ///   a full duration everywhere — but a boolean has no way to say *"look at where they
    ///   were"*, so suppressing the false completions also suppressed the true ones.
    ///
    ///   Defaults to `.finished` because the callers that reach here without saying
    ///   otherwise (mark-played) genuinely mean the episode counts. That is the safer
    ///   direction for a default to be wrong in: a new call site that forgets keeps today's
    ///   behaviour rather than silently dropping a real completion. Skip Outro says
    ///   `.skippedOutro`, the one intent besides running out that Archive on Complete hides for.
    /// - Returns: the transition task when an advance was started, so a caller can await the load
    ///   instead of observing `isAdvancingQueue`; `nil` when nothing started (a playlist moment,
    ///   an advance already in flight, or nothing below in Up Next, which pauses an unfinished
    ///   episode in place and stops a finished one: `endNextWithNothingBelow`). Existing callers ignore it.
    @discardableResult
    func skipToNext(autoPlay: Bool = true, intent: AdvanceIntent = .finished,
                    authorization: AgentCommandAuthorization? = nil) -> Task<Void, Never>? {
        guard authorization?.isCurrent != false,
              authorization == nil || queueRestorationState == .ready else { return nil }
        if let deferred = deferPlaybackTransition({ $0.skipToNext(autoPlay: autoPlay, intent: intent) }) { return deferred }
        recordMacPlaybackCommand()
        // A playlist moment: "next" is the next moment, never Up Next — and never a
        // completion of the underlying episode, whatever the intent.
        if currentItem?.isPlaylistSegment == true {
            logger.info("⟦PLAYLIST⟧ next → the playlist")
            onSegmentEvent?(.requestNext)
            return nil
        }
        // Guard: prevent re-entry from periodic time observer firing
        // multiple times before async playEpisode completes
        guard !isAdvancingQueue else {
            logger.debug("skipToNext: already advancing, ignoring")
            return nil
        }

        // Fire the completion for the outgoing item BEFORE the empty-queue guard.
        //
        // The guard used to return first, so Skip Outro on the LAST episode in Up Next
        // stopped playback and recorded nothing — the one case where the listener most
        // obviously finished. `handlePlaybackCompleted` already fires before it stops, and
        // the two paths have to agree. What is left in Up Next decides what plays next; it
        // has never had anything to say about whether this episode counted.
        if let completed = currentItem {
            if advanceCompletesCurrentItem(intent) {
                logger.notice("Skipping from: \(completed.title)")
                fireEpisodeCompleted(completed, naturally: intent == .skippedOutro)
            } else {
                logger.notice("Skipping from (not a completion — \(Int(self.currentPosition))s of \(Int(self.currentDuration))s): \(completed.title)")
            }
        }

        guard let next = episodeNextWillPlay else {
            logger.info("No next item in queue")
            endNextWithNothingBelow()
            return nil
        }
        // Skip Outro is the episode ending, so "stop after this episode" (DriftOff) is asked here as at the natural end
        // (`handlePlaybackCompleted`). Next and mark-played are the listener's own acts and are not asked.
        if intent == .skippedOutro, let shouldAdvance = shouldAutoAdvanceToNextEpisode, !shouldAdvance() {
            logger.info("Skip Outro advance vetoed by shouldAutoAdvanceToNextEpisode — stopping")
            stop()
            return nil
        }
        // Whether the episode being left goes back to the top of Up Next (after the completion above, which rules it out).
        let returnsOutgoing = currentItem.map(nextLeavesInUpNext) ?? false

        invalidatePendingEpisodeWork()
        wantsPlayback = autoPlay
        logger.notice("Skipping to next: \(next.title)")
        return startQueueTransition(next, autoPlay: autoPlay, reactivate: false, name: "SkipToNext",
                                    returningOutgoing: returnsOutgoing, authorization: authorization)
    }

    /// Next leaves `outgoing` in Up Next, at the top, when it is unfinished (not a
    /// playlist moment, not played, its completion not reported by this advance) and was heard for `leftByNextHeardSeconds` or
    /// more since it started (`heardSinceStart`, not its position). Otherwise Next drops it, as before.
    private func nextLeavesInUpNext(_ outgoing: QueueItem) -> Bool {
        guard !outgoing.isPlaylistSegment, !outgoing.isPlayed, !completionAlreadyReported(for: outgoing.id) else { return false }
        let leaves = heardSinceStart >= Self.leftByNextHeardSeconds
        logger.info("⟦NEXT⟧ \(outgoing.title): \(Int(self.heardSinceStart))s heard since it started — \(leaves ? "left at the top of Up Next" : "dropped", privacy: .public)")
        return leaves
    }

    /// Next found nothing below in Up Next: skipToNext's own check, and an advance whose Up Next was emptied before its load
    /// could start (`startQueueTransition`).
    ///
    /// An unfinished episode stays loaded, paused where it is (the web's stopHere), so iOS
    /// never unloads on Next for an unfinished episode. A pause is not a stop: when the pause changed
    /// playback, the owner is told (`.nextFoundNothingBelow`) and keeps the pause hold, a now-playing claim at the final
    /// position, as for any other pause. A pause that paused nothing raises nothing, like `pause()` itself. It used to
    /// `stop()` and clear the server's now-playing.
    ///
    /// A finished episode (its completion reported for this advance: past the bar, mark-played, Skip Outro, the end of the
    /// episode) still stops: its completion is the clear. So does a playlist moment, or nothing current.
    private func endNextWithNothingBelow() {
        guard let outgoing = currentItem, !outgoing.isPlaylistSegment else {
            logger.debug("⟦NEXT⟧ nothing below, and no episode of the listener's is current — stopping")
            stop()
            return
        }
        guard !completionAlreadyReported(for: outgoing.id) else {
            logger.debug("⟦NEXT⟧ nothing below — \(outgoing.title) was completed by this advance, so it stops; its completion clears now-playing")
            stop()
            return
        }
        // Read before `pause()`, which drops the intent and ends the advance this may be inside of.
        let changesPlayback = isPlaying || playbackIsIntended || isInEpisodeTransition
        logger.info("⟦NEXT⟧ nothing below — paused in place: \(outgoing.title) at \(Int(self.currentPosition))s")
        pause()
        if changesPlayback { onEngineTransportEvent?(.nextFoundNothingBelow) }
    }

    /// Restart current episode from the beginning — or, in a playlist, the previous moment
    /// (seeking to 0 would play the episode's uncurated start).
    func skipToPrevious() {
        recordMacPlaybackCommand()
        if currentItem?.isPlaylistSegment == true {
            logger.info("⟦PLAYLIST⟧ previous → the playlist")
            onSegmentEvent?(.requestPrevious)
            return
        }
        remoteSeek(.to(0))
    }
    
    /// Execute a configurable remote command action (AirPods, lock screen).
    func executeRemoteAction(_ action: RemoteCommandAction) {
        switch action {
        case .skipBack:
            // The loaded show's distance, else the global: AirPods double-tap and the lock screen's previous.
            handleRemoteSkipBackward(Double(skipIntervals.backward))
        case .skipForward:
            // The loaded show's distance, else the global.
            handleRemoteSkipForward(Double(skipIntervals.forward))
        case .previousEpisode:
            skipToPrevious()
        case .nextEpisode:
            // Headphones, a car button, the lock screen. Nothing in the gesture says "I
            // finished this" — but nothing says the opposite either, and treating every
            // one of them as "not finished" is what stopped recording the listens that
            // ended ninety seconds from the end. The position is the only evidence there is.
            skipToNext(intent: .byPosition)
        }
    }
    
    // MARK: - Playback Completion & Auto-Advance

    /// True when an "end of track" report arrives while playback is nowhere near the
    /// actual end — a stream failure disguised as completion (common in Simulator).
    ///
    /// Single definition on purpose. This predicate used to be written out three times
    /// (`handlePlaybackCompleted`, `testableIsSpuriousCompletion`,
    /// `testableHandlePlaybackCompleted`), so a test that drove one of the seams was
    /// asserting against a copy of the rule rather than the rule itself, and could keep
    /// passing after the real guard changed. All three now read this property.
    private var isSpuriousCompletion: Bool {
        currentDuration > 30 && (currentDuration - currentPosition) > 10
    }

    /// The end of the item while a bound governs it: the clip or the playlist moment ends,
    /// not the episode — no completion, no auto-advance. True when it handled the end.
    ///
    /// One definition, called by `handlePlaybackCompleted` and by its synchronous test
    /// mirror `testableHandlePlaybackCompleted`, so the mirror cannot drift from it.
    private func endOfItemEndsABound() -> Bool {
        // A clip whose end is the episode's end arrives here, before any tick reaches
        // `tEnd`. It is still the clip ending: pause, offer the affordance (a clip) or hand
        // off to the playlist (a moment), and neither complete nor advance.
        if clipState.isArmed(for: currentItem?.id) {
            logger.notice("End of item inside an armed clip — ending the clip, not the episode")
            finishClip()
            return true
        }
        // A playlist moment whose bound already fired (parked at the playlist's end): the
        // file running out is still not the episode finishing, and Up Next is not next.
        if currentItem?.isPlaylistSegment == true {
            logger.notice("⟦PLAYLIST⟧ end of item on a finished moment — pausing; not a completion")
            pause()
            return true
        }
        return false
    }

    @discardableResult
    private func handlePlaybackCompleted() -> Task<Void, Never>? {
        logger.info("handlePlaybackCompleted: pos=\(self.currentPosition)s dur=\(self.currentDuration)s loading=\(self.isLoadingNewEpisode) advancing=\(self.isAdvancingQueue) item=\(self.currentItem?.title ?? "nil")")
        guard !isAdvancingQueue, !isLoadingNewEpisode else { return nil }
        endOfActiveItemHandled = true

        // Secondary sanity guard: a genuinely completed episode always has a
        // known duration, so reject duration==0 completions. NOTE: the primary
        // defense against the stale currentItem→nil KVO from a swap now lives in
        // handleCurrentItemChanged (it keys on the LIVE player.currentItem);
        // this guard no longer relies on currentDuration being 0 during load
        // (playEpisode seeds it nonzero up front).
        guard currentDuration > 0 else {
            logger.debug("Ignoring completion with duration=0")
            return nil
        }
        
        // Refresh position directly from AVPlayer — the periodic time observer
        // may be stale in the background, causing a real completion to look
        // spurious (currentPosition far from currentDuration).
        let actualPosition = player.currentTime().seconds
        if actualPosition.isFinite && actualPosition > 0 {
            currentPosition = actualPosition
        }
        
        // Guard: spurious "end of track" — if we're nowhere near the actual end,
        // this is a stream failure disguised as completion (common in Simulator).
        // Treat it as an error and attempt recovery instead of advancing.
        if isSpuriousCompletion {
            self.logger.warning("Spurious completion at \(self.currentPosition)s / \(self.currentDuration)s — attempting recovery instead")
            self.handlePlaybackError(NSError(domain: "AudioManager", code: -1, userInfo: [
                NSLocalizedDescriptionKey: "Playback ended unexpectedly at \(Int(self.currentPosition))s of \(Int(self.currentDuration))s"
            ]))
            return nil
        }

        if endOfItemEndsABound() { return nil }

        isAdvancingQueue = true
        
        guard let completed = currentItem else {
            isAdvancingQueue = false
            stop()
            return nil
        }
        
        logger.info("Episode completed: \(completed.title)")
        fireEpisodeCompleted(completed, naturally: true)
        
        // The next item in the upcoming queue, past the rows Next left
        guard let next = episodeNextWillPlay else {
            logger.info("Queue finished — no more items")
            isAdvancingQueue = false
            stop()
            return nil
        }
        
        // Check if external code (e.g., sleep timer "DriftOff Mode") vetoes auto-advance
        if let shouldAdvance = shouldAutoAdvanceToNextEpisode, !shouldAdvance() {
            logger.info("Auto-advance vetoed by shouldAutoAdvanceToNextEpisode — stopping")
            isAdvancingQueue = false
            stop()
            return nil
        }
        
        logger.info("Auto-advancing to: \(next.title)")
        return startQueueTransition(next, autoPlay: true, reactivate: true, name: "AutoAdvance")
    }

    /// Shared by automatic completion and explicit skip: the queued item stays
    /// in place until its owned load adopts it. Capture the player before Task
    /// scheduling so even a replacement before task entry invalidates this work.
    ///
    /// `next` is the head when the advance was decided, not a promise. Between that moment and
    /// the load (session activation after an end-of-item can take hundreds of ms) anything may
    /// edit Up Next: a Play Next, a Pro pull, a drag to the top, a clear. The transition belongs
    /// to the listener's intent to keep listening, not to one episode, so it loads what Next plays
    /// when it gets there (`episodeNextWillPlay`), and finishes like Next with nothing below if nothing is left
    /// (`endNextWithNothingBelow`: a finished episode stops, an unfinished one pauses in place). It is
    /// abandoned only by a newer decision (a generation change, a new player, a pause or stop),
    /// never by an edit to the queue, which used to leave a finished episode current and the
    /// engine empty, with nothing logged.
    ///
    /// `returningOutgoing`: a SkipToNext that leaves the episode it is leaving at the top of Up Next (`leftByNext`).
    @discardableResult
    private func startQueueTransition(_ next: QueueItem, autoPlay: Bool, reactivate: Bool,
                                      name: String, returningOutgoing: Bool = false,
                                      authorization: AgentCommandAuthorization? = nil) -> Task<Void, Never> {
        let generation = playEpisodeGeneration
        let requestedPlayer = player
        advancingQueueOwner = generation
        isAdvancingQueue = true
        let release = queueTransitionProtection(name)
        return Task {
            defer {
                release?()
                if advancingQueueOwner == generation {
                    advancingQueueOwner = nil
                    isAdvancingQueue = false
                }
            }
            @MainActor func ownsTransition() -> Bool {
                !Task.isCancelled && playEpisodeGeneration == generation
                    && authorization?.isCurrent != false
                    && player === requestedPlayer && (!autoPlay || wantsPlayback)
            }
            guard ownsTransition() else {
                logger.info("\(name): superseded before it started — leaving the newer decision alone")
                return
            }
            #if os(iOS)
            if reactivate {
                await sessionActivator.activate()
                guard ownsTransition() else {
                    logger.info("\(name): superseded during session activation — leaving the newer decision alone")
                    return
                }
            }
            #endif
            guard let head = episodeNextWillPlay else {
                logger.info("\(name): Up Next was emptied before \(next.title) could start — nothing below")
                endNextWithNothingBelow()
                return
            }
            if head.id != next.id {
                logger.info("\(name): Up Next's head changed from \(next.title) to \(head.title) — advancing to \(head.title)")
            }
            await playEpisode(head, preserveCurrent: false, autoPlay: autoPlay, advanceOwner: generation,
                              returnsOutgoingToUpNext: returningOutgoing, authorization: authorization)
        }
    }

    /// Plays one CHOSEN Up Next row as an advance, with the two protections `startQueueTransition` gives every other advance: the
    /// background-task lease for the whole load, and the `isAdvancingQueue` latch that keeps a second skip, Mark Played, Skip Outro
    /// or a Play press out of it. For a caller that has already decided which row follows (the Up Next driver, after a clip row):
    /// `startQueueTransition` loads the head of Up Next, and after a clip the head is the episode the driver has just put back on
    /// top, not the row it chose.
    ///
    /// The hop is silent and unattended (the screen is usually locked, the engine emptied by the session's end), so without the
    /// lease the app can be suspended before the row starts. Superseded by a newer decision (a stop, a pause, another play) like
    /// any advance; `autoPlay` is always true.
    ///
    /// - Returns: the transition task, so a caller can await the load.
    @discardableResult
    func playUpNextRow(_ row: QueueItem, name: String) -> Task<Void, Never> {
        if let deferred = deferPlaybackTransition({ $0.playUpNextRow(row, name: name) }) { return deferred }
        // A newer decision: bumps the generation, so this advance's owner stamp differs from any transition the caller is
        // inside of (the router runs inside `startQueueTransition`'s task, whose `defer` must not lower this latch).
        invalidatePendingEpisodeWork()
        wantsPlayback = true
        let generation = playEpisodeGeneration
        let requestedPlayer = player
        advancingQueueOwner = generation
        isAdvancingQueue = true
        let release = queueTransitionProtection(name)
        logger.notice("⟦CLIPROW⟧ \(name): playing \(row.id, privacy: .public) as an advance")
        return Task {
            defer {
                release?()
                if advancingQueueOwner == generation {
                    advancingQueueOwner = nil
                    isAdvancingQueue = false
                }
            }
            guard !Task.isCancelled, playEpisodeGeneration == generation, player === requestedPlayer, wantsPlayback else {
                logger.info("\(name): superseded before it started — leaving the newer decision alone")
                return
            }
            await playEpisode(row, initialPosition: TimeInterval(row.positionSeconds), preserveCurrent: false, autoPlay: true,
                              advanceOwner: generation)
        }
    }

    /// The background-task lease every advance holds (`startQueueTransition`, `playUpNextRow`), for an advance that finishes
    /// outside this type: an Up Next clip's first part loads in the run player after the transition that reached its row has
    /// returned. The caller ends it with the returned closure; nil under XCTest and off iOS, as for every advance.
    func advanceProtection(name: String) -> (@Sendable () -> Void)? {
        queueTransitionProtection(name)
    }

    private static func acquireQueueTransitionProtection(_ name: String) -> (@Sendable () -> Void)? {
        #if os(iOS)
        guard NSClassFromString("XCTestCase") == nil else { return nil }
        let app = UIApplication.shared
        return SuspensionGuard.acquireBackgroundTask(name: name, begin: { name, expire in
            app.beginBackgroundTask(withName: name, expirationHandler: expire)
        }, end: { app.endBackgroundTask($0) })
        #else
        return nil
        #endif
    }

    // MARK: - Effects tap attachment

    /// The item the tap was last requested for, so a lazy attach from an
    /// effect toggle cannot double-attach to the item the build already served.
    @ObservationIgnored private var effectsTapAttachedItemID: ObjectIdentifier?

    /// True when some effect needs the tap on the playing item.
    private var anyAudioEffectEnabled: Bool {
        skipSilenceEnabled || volumeBoostEnabled || voiceBoostEnabled || normalizeLoudnessEnabled
    }

    /// Lazily attaches the tap when an effect is switched on mid-episode and
    /// the item was built without one (every effect was off at build time).
    private func attachEffectsTapIfNeeded() {
        guard anyAudioEffectEnabled, let playerItem = activePlayerItem else { return }
        requestEffectsTapAttach(to: playerItem, asset: playerItem.asset)
    }

    /// Hands `playerItem` to the tap, once per item.
    ///
    /// Fire-and-forget on purpose: attaching needs an async track load, and
    /// playback must not wait on it. If it fails — HLS, no audio track, a tap
    /// the system refuses — `attach` logs and returns false and the episode
    /// plays unprocessed. Never fail the play for an effect.
    private func requestEffectsTapAttach(to playerItem: AVPlayerItem, asset: AVAsset) {
        guard effectsTapAttachedItemID != ObjectIdentifier(playerItem) else { return }
        effectsTapAttachedItemID = ObjectIdentifier(playerItem)
        effectsTapAttachRequestCount += 1
        Task { [weak self, weak playerItem] in
            guard let self, let playerItem else { return }
            await self.audioEffects.attach(to: playerItem, asset: asset)
        }
    }

    // MARK: - Error Handling & Stream Recovery

    /// A failure reported by an `AVPlayerItem` (`AVPlayerItemFailedToPlayToEndTime`, or the
    /// item's `.failed` status), with the item that reported it.
    ///
    /// Attributed to `currentItem` only when it comes from the item `playEpisode` loaded
    /// for it (`activePlayerItem`). Until the incoming item is inserted, a failure is the
    /// OUTGOING item's, e.g. a stream that stalled while the listener tapped something else.
    /// `attemptStreamRecovery` would take `currentItem` (the incoming episode) and the
    /// outgoing playhead, and its parked retry would outlive the incoming episode's healthy
    /// load and reload it at the wrong offset.
    private func handleItemFailure(from item: AVPlayerItem?, error: Error) {
        guard isActivePlayerItem(item) else {
            logger.info("Ignoring a failure from an item that was not loaded for \(self.currentItem?.title ?? "nil"): \(error.localizedDescription)")
            return
        }
        handlePlaybackError(error)
    }

    private func handlePlaybackError(_ error: Error) {
        logger.error("Playback error: \(error.localizedDescription)")

        // Report to telemetry (fire-and-forget)
        onPlaybackError?(
            currentItem?.audioUrl,
            currentItem?.id,
            currentItem?.podcastUrl,
            error.localizedDescription,
            recoveryAttempts
        )

        // Evaluated BEFORE the cap guard, or a genuinely new outage that arrives
        // with an exhausted counter would go terminal without ever being considered.
        creditRecoveryBudgetIfNewOutage()

        guard !isRecovering, recoveryAttempts < Self.maxRecoveryAttempts else {
            // Order matters, and `isRecovering` is tested FIRST. A duplicate
            // failure event for a failure whose retry is still parked
            // (`isRecovering`) means nothing new has failed — one stream failure
            // raises *both* the FailedToPlayToEnd notification and the item-status
            // KVO. Testing the attempt count first meant that on the failure which
            // reaches the cap, its own duplicate delivery took the exhausted branch:
            // it cancelled the final parked retry and painted terminal failure one
            // backoff early. (Latent until the cap became reachable at all.)
            if isRecovering {
                // Drop it and leave the retry, the user's intent and the UI alone:
                // painting the failure here put "Playback failed. Check your
                // connection." and a Retry button in front of the user after zero
                // completed retries.
                logger.debug("Duplicate failure event while a retry is parked — ignoring")
            } else {
                logger.error("Recovery exhausted after \(self.recoveryAttempts) attempts")
                abandonPlaybackAfterExhaustedRecovery()
            }
            return
        }

        attemptStreamRecovery()
    }

    /// The retry budget is per **outage**, not per episode lifetime.
    ///
    /// The retry restores the count its own `playEpisode` would have zeroed, which
    /// is what makes the cap enforceable — but on its own it also makes the budget
    /// permanent for the rest of the episode: nothing clears it when a recovery
    /// SUCCEEDS (`subscribeToConnectivityRestoration`'s reset only fires while
    /// `errorMessage != nil`, and a successful recovery has already cleared that).
    /// A two-hour episode on flaky-but-"connected" wifi — the population this whole
    /// path exists for, and one the offline branch never covers — would then hit
    /// terminal failure on its sixth independent hiccup, having played through all
    /// five earlier ones without the user noticing.
    ///
    /// So: if the stream played a real distance past where it last failed, the
    /// previous outage is over and this is a new one. The margin, not readiness, is
    /// the signal — see `newOutageMarginSeconds`. The mark moves on EVERY failure
    /// (not just outage starts), so a stream that dies every 20 seconds still
    /// exhausts its budget instead of ratcheting the mark forward for free.
    private func creditRecoveryBudgetIfNewOutage() {
        // `observedPlaybackPosition`, NOT `currentPosition`: the credit must be
        // driven by audio the engine actually produced. `currentPosition` has
        // legitimate non-playback writers — `adoptRemotePosition` writes another
        // device's position into it on every Pro sync pull — and keying the credit
        // there let a sync pull hand a dead stream a fresh 5-attempt budget and
        // restart its backoff at rung 0 without a single sample of audio playing.
        // `nil` means nothing has played on this item, so there is nothing to
        // credit and nothing worth marking.
        guard let position = observedPlaybackPosition else { return }
        // An unloaded/failed item reports NaN; a mark taken from it means nothing.
        guard position.isFinite else { return }
        defer { lastFailurePosition = position }

        guard let lastFailure = lastFailurePosition, recoveryAttempts > 0 else { return }
        guard position > lastFailure + Self.newOutageMarginSeconds else { return }

        logger.info("Stream played \(position - lastFailure)s past the last failure — new outage, restoring the retry budget")
        recoveryAttempts = 0
    }

    private func attemptStreamRecovery() {
        guard var item = currentItem else { return }

        // A retry left over from an earlier failure is stale the moment a new
        // one is scheduled. `handlePlaybackError`'s `!isRecovering` gate does
        // NOT already cover this: `subscribeToConnectivityRestoration` clears
        // `isRecovering` and calls in here directly, so recovery can be entered
        // with a retry still parked. Its entry condition (`errorMessage != nil`)
        // is satisfiable in that state — e.g. `playEpisode`'s "Invalid audio URL"
        // bail, for a load a failure event raced during one of its awaits.
        cancelPendingRecovery(reason: "superseded by a fresh recovery attempt")

        isRecovering = true
        recoveryAttempts += 1
        let attempt = recoveryAttempts
        let position = currentPosition

        if item.localAudioResolutionPolicy == .verifiedSource {
            let scheduleIndex = min(attempt - 1, Self.recoveryBackoffSchedule.count - 1)
            scheduleRecoveryRetry(item: item, position: position,
                backoff: Self.recoveryBackoffSchedule[scheduleIndex], invalidateUrl: true,
                refreshVerifiedSource: true)
            return
        }

        // Check for a local download before retrying network — if the episode
        // is downloaded, skip the backoff delay and play immediately from disk.
        if item.localFileUrl == nil, let resolver = localFileResolver,
           let localUrl = resolver(item) {
            item.localFileUrl = localUrl
            logger.info("Stream recovery: found local download for \(item.title), using offline playback")
            scheduleRecoveryRetry(item: item, position: position,
                                  backoff: 0, invalidateUrl: false)
            return
        }
        
        // ── Network-aware gate: don't burn retries when offline ──
        // If we have a network monitor and it says we're disconnected,
        // skip the retry and wait for the connectivity callback instead.
        if let monitor = networkMonitor, !monitor.isConnected {
            logger.info("Stream recovery: offline — waiting for connectivity instead of retrying (attempt \(attempt))")
            // Clear the buffering flag: nothing is connecting while offline,
            // and buffering outranks errorMessage in nowPlayingStatusSubtitle —
            // a stuck flag would pin "Connecting…" on CarPlay instead of the
            // offline message below.
            isBuffering = false
            errorMessage = PlaybackErrorCopy.offlineWillRetry
            // Keep episode metadata visible on CarPlay/lock screen during offline wait
            updateNowPlayingInfo(for: item)
            isRecovering = false
            // Don't increment — we'll get a fresh chance via onConnectivityRestored
            recoveryAttempts = max(0, recoveryAttempts - 1)
            return
        }
        
        // ── Escalating backoff: 5s, 10s, 15s, 20s, 30s ──
        let scheduleIndex = min(attempt - 1, Self.recoveryBackoffSchedule.count - 1)
        let backoff = Self.recoveryBackoffSchedule[scheduleIndex]
        logger.info("Stream recovery attempt \(attempt)/\(Self.maxRecoveryAttempts) in \(backoff)s")

        scheduleRecoveryRetry(item: item, position: position,
                              backoff: backoff, invalidateUrl: true)
    }

    /// Schedule the retry that stream recovery waits out.
    ///
    /// `item` and `position` are **failure-time** state, and the retry sits in a
    /// backoff first — during which the user can skip, switch episode, pause or
    /// stop. Each of those supersedes the retry, so the body re-checks the world
    /// before it touches playback.
    ///
    /// Whether to resume audio is deliberately **not** captured: it is read from
    /// `wantsPlayback` at fire time. Capturing it would reintroduce, in
    /// miniature, the very bug this method exists to fix — a value fixed at
    /// failure time overriding what the user has done since.
    ///
    /// It reads `wantsPlayback` and **not** `isPlaying`, at either time. The
    /// rate observer sets `isPlaying = false` on its own the moment the stream
    /// dies, so by the time `handlePlaybackError` runs it may already be `false`
    /// for a user who never stopped listening — using it would reload the
    /// episode paused and make recovery look like it had silently stopped
    /// working.
    ///
    /// Cancellation alone would not be enough: `Task.sleep` under `try?`
    /// swallows `CancellationError` and returns *normally*, so a cancelled
    /// backoff falls straight through into the lines below it. The explicit
    /// `Task.isCancelled` check is what makes cancellation stick — and it is the
    /// *only* conjunct that catches a retry cancelled and immediately replaced
    /// by a fresh one for the same episode, which leaves `isRecovering` true and
    /// `currentItem` unchanged.
    private func scheduleRecoveryRetry(
        item: QueueItem,
        position: TimeInterval,
        backoff: TimeInterval,
        invalidateUrl: Bool,
        refreshVerifiedSource: Bool = false
    ) {
        recoveryTask = Task { [weak self] in
            guard let self else { return }
            var item = item
            var delay = backoff
            var shouldInvalidateURL = invalidateUrl
            if refreshVerifiedSource {
                // Retain the owned recovery handle until proof refresh and cancellation checks finish.
                await self.refreshLocalAudioSources?()
                guard self.recoveryIsStillCurrent(for: item, stage: "source refresh") else { return }
                item.localFileUrl = self.localFileResolver?(item)
                if item.localFileUrl != nil {
                    delay = 0
                    shouldInvalidateURL = false
                } else if let monitor = self.networkMonitor, !monitor.isConnected {
                    self.isBuffering = false
                    self.errorMessage = PlaybackErrorCopy.offlineWillRetry
                    self.updateNowPlayingInfo(for: item)
                    self.isRecovering = false
                    self.recoveryAttempts = max(0, self.recoveryAttempts - 1)
                    self.recoveryTask = nil
                    return
                }
            }
            await self.recoveryBackoff(delay)

            guard self.recoveryIsStillCurrent(for: item, stage: "backoff") else { return }

            if shouldInvalidateURL {
                // Invalidate cached URL to get a fresh CDN token
                await self.urlResolver.invalidate(item.audioUrl)
                guard self.recoveryIsStillCurrent(for: item, stage: "URL invalidation") else { return }
            }

            // We *are* the recovery — drop the handle before handing control to
            // `playEpisode`, whose own `cancelPendingRecovery()` would otherwise
            // cancel the task it is currently running inside. `playEpisode` also
            // clears `isRecovering`, so this body must not touch it afterwards.
            self.recoveryTask = nil

            // This call IS the retry, not a fresh playback intent, so it tells
            // `playEpisode` to keep the retry budget and the outage marks
            // (`isRecoveryRetry`). Resetting them there and restoring them after the
            // call left a window (the reload's own seek) in which a failure found a
            // zeroed count: the cap never tripped and a dead URL retried forever.
            // There is nothing to restore afterwards. A load the user starts while
            // this one is suspended still resets, because it is not a retry. The
            // budget is re-earned per OUTAGE, not per episode: see
            // `creditRecoveryBudgetIfNewOutage()`.
            await self.playEpisode(item, initialPosition: position, autoPlay: self.wantsPlayback, isRecoveryRetry: true)
        }
    }

    /// Is the retry currently executing still the one the app wants?
    ///
    /// One helper rather than two hand-written guards, so the checks cannot
    /// drift apart between the stages that use them.
    ///
    /// Deliberately does **not** clear `isRecovering` when it returns `false`:
    /// whoever superseded this retry already owns that flag, and a newer retry
    /// may have set it — clearing it here would strand that one.
    private func recoveryIsStillCurrent(for item: QueueItem, stage: String) -> Bool {
        guard !Task.isCancelled, isRecovering, currentItem?.id == item.id else {
            logger.info("Stream recovery for \(item.title) superseded during \(stage) — not retrying")
            return false
        }
        if item.localAudioResolutionPolicy == .verifiedSource,
           currentItem?.podcastUrl != item.podcastUrl || currentItem?.audioUrl != item.audioUrl {
            logger.info("Verified stream recovery source changed — not retrying")
            return false
        }
        return true
    }

    /// Abandon a pending stream-recovery retry. Called wherever the user's
    /// intent supersedes it: another episode is started, playback is paused, or
    /// the engine is stopped. Clears `isRecovering` too, so neither the
    /// "Reconnecting…" subtitle nor the `!isRecovering` gate in
    /// `handlePlaybackError` stays stuck on a retry that will never run.
    private func cancelPendingRecovery(reason: String) {
        guard recoveryTask != nil || isRecovering else { return }
        // Only log when a retry was genuinely parked. The retry's own call into
        // `playEpisode` reaches here with the handle already released, and
        // logging "Abandoning" as a recovery *succeeds* misreads badly in triage.
        if recoveryTask != nil {
            logger.info("Abandoning stream recovery — \(reason)")
        }
        recoveryTask?.cancel()
        recoveryTask = nil
        isRecovering = false
    }

    /// The genuinely terminal route: retries are exhausted, so nothing may start
    /// audio again on its own.
    ///
    /// Deliberately separate from `enterPlaybackFailedState()`, which only paints
    /// the failure. That separation isn't load-bearing at runtime today —
    /// `enterPlaybackFailedState()` has exactly one production caller (this
    /// method, below), so with nothing else calling it, moving the intent
    /// clear inside would be behaviour-identical. It stays out here because
    /// `enterPlaybackFailedState()` is `internal` and directly driven by a
    /// test (`CarPlayOfflineNowPlayingTests:171`) as a pure "paint the
    /// failure" primitive: a future second caller that paints a failure
    /// without meaning "give up" must not silently inherit an intent clear
    /// it never asked for.
    private func abandonPlaybackAfterExhaustedRecovery() {
        // One stream failure is delivered twice, and both reach here: the owner books giving up once.
        let alreadyFailed = errorMessage == PlaybackErrorCopy.playbackFailed
        cancelPendingRecovery(reason: "recovery exhausted")
        // Without this, `subscribeToConnectivityRestoration` re-enters recovery
        // when the network returns and the retry resumes from a still-true
        // intent — audio self-starting after a failure the user was told about.
        wantsPlayback = false
        enterPlaybackFailedState()
        if !alreadyFailed { onEngineTransportEvent?(.recoveryExhausted) }
    }

    /// Terminal failure: recovery exhausted. Stops the engine (hard rule: cap
    /// retries, then stop) and surfaces the failure on CarPlay/lock screen.
    /// Clears isBuffering — buffering outranks the error in
    /// nowPlayingStatusSubtitle, so a stuck flag would show "Connecting…"
    /// forever while nothing is connecting.
    ///
    /// A segment item's failure is reported once, on the call that moves the engine INTO the failed state
    /// (`SegmentPlaybackEvent.failed`). One stream failure is delivered twice (the failed-to-play-to-end
    /// notification and the item-status KVO) and both reach here once the budget is spent. Only a new load
    /// (`playEpisode`), connectivity returning, or the download store becoming ready clears the failure,
    /// and then the next failure reports again. Internal for unit testing.
    func enterPlaybackFailedState() {
        recordMacPlaybackCommand()
        let alreadyFailed = errorMessage == PlaybackErrorCopy.playbackFailed
        isBuffering = false
        errorMessage = PlaybackErrorCopy.playbackFailed
        player.pause()
        // Stopping playing audio is an observation, as in
        // `handlePlayerRateChange`. Its rate update can arrive after this, and
        // then sees no transition to stamp.
        if isPlaying { stampPlaybackEvent() }
        // The engine is stopped, so say so. `togglePlayPause()` branches on this
        // flag: left at true it sends the user's next play tap to `pause()`, and
        // the play button appears dead.
        isPlaying = false
        pendingPlaybackRate = nil
        updateNowPlayingPlaybackState()
        if let item = currentItem { updateNowPlayingInfo(for: item) }
        // A part of a topic or moment run whose stream gave up ends the run: tell the driver, which never
        // skips ahead to the next part. An ordinary episode's failure is the listener's.
        if !alreadyFailed, let item = currentItem, item.isPlaylistSegment {
            onSegmentEvent?(.failed(itemId: item.id))
        }
    }

    /// Subscribes to the network monitor's connectivity restoration callback.
    /// When connectivity returns after an outage, auto-resets recovery attempts
    /// and retries playback if the player is in an error state.
    /// Must be called after setting `networkMonitor`.
    func subscribeToConnectivityRestoration() {
        networkMonitor?.onConnectivityRestored = { [weak self] in
            guard let self else { return }
            
            // Only auto-retry if there's a pending error (recovery exhausted or offline message)
            guard self.errorMessage != nil, self.currentItem != nil else {
                self.logger.debug("Connectivity restored but no pending error — no action needed")
                return
            }
            
            self.logger.info("Connectivity restored — auto-retrying playback")
            self.errorMessage = nil
            self.recoveryAttempts = 0
            self.lastFailurePosition = nil
            self.isRecovering = false
            self.attemptStreamRecovery()
        }
    }
    
    // MARK: - AVPlayerItem Observers
    
    /// May a duration reported by the item `\.duration` KVO be published as
    /// `currentDuration`?
    ///
    /// The guard used to be `!= .indefinite` alone, which is not enough. An
    /// **invalid** `CMTime` — what an item that failed to load reports — is
    /// neither `.indefinite` nor finite, so it sailed through and published `NaN`.
    /// Every consumer downstream then had to defend itself against a NaN duration,
    /// and `Int(NaN)` is a runtime **trap**: on the episode-completion push that
    /// meant a crash during background playback, where the app is invisible and a
    /// crash is just silence the user discovers later.
    ///
    /// Extracted as a static so the guard can be driven directly — the KVO closure
    /// itself needs a real `AVPlayerItem` in a failure state to exercise.
    nonisolated static func isPublishableDuration(_ duration: CMTime) -> Bool {
        duration.isValid && duration.seconds.isFinite
    }

    private func observePlayerItem(_ playerItem: AVPlayerItem) {
        // Clear previous observers
        itemObservers.forEach { $0.invalidate() }
        itemObservers.removeAll()
        
        // Observe buffer state
        let bufferObserver = playerItem.observe(\.isPlaybackBufferEmpty) { [weak self] item, _ in
            guard let self else { return }
            DispatchQueue.main.async {
                self.handleBufferEmptyChange(from: item, isEmpty: item.isPlaybackBufferEmpty)
            }
        }
        itemObservers.append(bufferObserver)
        
        let likelyObserver = playerItem.observe(\.isPlaybackLikelyToKeepUp) { [weak self] item, _ in
            guard let self else { return }
            DispatchQueue.main.async {
                self.handleLikelyToKeepUp(from: item, likely: item.isPlaybackLikelyToKeepUp)
            }
        }
        itemObservers.append(likelyObserver)
        
        // Observe duration
        let durationObserver = playerItem.observe(\.duration) { [weak self] item, _ in
            guard let self, Self.isPublishableDuration(item.duration) else { return }
            DispatchQueue.main.async {
                self.applyPublishedDuration(item.duration.seconds, from: item)
            }
        }
        itemObservers.append(durationObserver)
        
        // Observe status: apply a deferred rate / re-kick on ready, recover on failure.
        let statusObserver = playerItem.observe(\.status) { [weak self] item, _ in
            guard let self else { return }
            DispatchQueue.main.async {
                // Ignore status changes for an item that's no longer current —
                // rapid auto-advance can leave a stale item briefly observed.
                guard self.isActivePlayerItem(item) else { return }
                #if os(macOS)
                self.macSeekReadinessRevision &+= 1
                #endif
                switch item.status {
                case .readyToPlay:
                    self.handleItemReadyToPlay()
                case .failed:
                    if let error = item.error { self.handleItemFailure(from: item, error: error) }
                default:
                    break
                }
            }
        }
        itemObservers.append(statusObserver)
    }
    
    /// `item`'s `isPlaybackBufferEmpty` KVO, on the main queue.
    private func handleBufferEmptyChange(from item: AVPlayerItem, isEmpty: Bool) {
        guard isActivePlayerItem(item) else {
            logger.debug("Ignoring a buffer-empty change: it is not from the item loaded for \(self.currentItem?.title ?? "nil")")
            return
        }
        // A failed/offline item always reports an empty buffer — don't
        // let that re-pin "Connecting…" over an offline/error message.
        isBuffering = isEmpty && errorMessage == nil
        // Push rate=0 to CarPlay/lock screen so it doesn't show
        // a "playing" state while no audio is flowing
        updateNowPlayingPlaybackState()
        // Refresh ONLY the subtitle ("Connecting…" / normal) on buffer
        // changes — calling the full updateNowPlayingInfo here would spawn
        // a fresh artwork load on every buffer toggle (the load storm that
        // let stale images win the race).
        if var live = MPNowPlayingInfoCenter.default().nowPlayingInfo {
            live[MPMediaItemPropertyArtist] = nowPlayingStatusSubtitle
            publishNowPlayingInfo(live)
        }
    }

    /// `item`'s `isPlaybackLikelyToKeepUp` KVO, on the main queue.
    private func handleLikelyToKeepUp(from item: AVPlayerItem, likely: Bool) {
        guard isActivePlayerItem(item) else {
            logger.debug("Ignoring a likely-to-keep-up change: it is not from the item loaded for \(self.currentItem?.title ?? "nil")")
            return
        }
        if likely {
            isBuffering = false
        }
    }

    /// A duration the `\.duration` KVO published for `item`, on the main queue.
    ///
    /// Applied only when `item` is the one `playEpisode` loaded for `currentItem` (`activePlayerItem`), the attribution rule
    /// the player's clock and its failures already follow. Invalidating the observation on an episode switch stops future
    /// callbacks; it cannot cancel a `main.async` block a background-thread firing has already enqueued. So A's block could
    /// land after the switch to B and write A's length over B's: every rule that judges "how near the end are we"
    /// (the completion threshold, Skip Outro's mark, the spurious-completion guard, the pushed `durationSec`) then held a
    /// *different episode's* length until B published its own. `activePlayerItem`, not `player.currentItem`: the engine holds
    /// A's item until B's is inserted, and the load in between already belongs to B.
    private func applyPublishedDuration(_ seconds: TimeInterval, from item: AVPlayerItem) {
        guard isActivePlayerItem(item) else {
            logger.debug("Ignoring a duration of \(Int(seconds))s: it is not from the item loaded for \(self.currentItem?.title ?? "nil")")
            return
        }
        currentDuration = seconds
        // Report the outro guard here rather than inside the predicate, which the
        // periodic observer would make say this twice a second. Reads
        // `skipOutroIsApplicable` rather than restating its negation, so the line
        // cannot end up describing a rule the app no longer follows. Without a
        // line somewhere, the user's symptom — "this show's short episodes never
        // skip" — has nothing to read.
        //
        // `duration` KVO can fire more than once for one item (a progressively
        // parsed file refines an initial estimate), so this is once *per published
        // duration*, not strictly once per episode. A repeated line is the right
        // trade against dropping the report when the refined value is the one that
        // crosses the bound. The guard above keeps a stale block from reporting A's
        // duration against B's already-resolved outro.
        if skipOutroSeconds > 0, currentDuration > 0, !skipOutroIsApplicable {
            logger.notice("Skip outro disabled for this episode — configured outro \(self.skipOutroSeconds)s is not shorter than its \(Int(self.currentDuration))s duration")
        }
    }

    // MARK: - Current Item Change
    
    /// Decide whether a currentItem change signals genuine queue exhaustion vs.
    /// a mid-swap transient. During a play()/skip swap, `player.removeAllItems()`
    /// emits a transient `currentItem → nil` that Combine delivers on the main
    /// queue AFTER the swap and AFTER `isLoadingNewEpisode` resets; by then the
    /// LIVE `player.currentItem` is the newly-inserted item, so requiring the
    /// LIVE item to be nil rejects the stale transient while still firing on a
    /// real end-of-queue (where the live item is genuinely nil). This is the
    /// primary defense against a spurious start-of-episode completion now that
    /// `playEpisode` seeds `currentDuration` nonzero before the swap.
    static func isQueueExhaustion(liveCurrentItemIsNil: Bool, isPlaying: Bool, isLoadingNewEpisode: Bool, isAdvancingQueue: Bool) -> Bool {
        liveCurrentItemIsNil && isPlaying && !isLoadingNewEpisode && !isAdvancingQueue
    }

    private func handleCurrentItemChanged(_ item: AVPlayerItem?) {
        // Decide on the LIVE player.currentItem, not the stale published `item`
        // (see isQueueExhaustion). `item` is intentionally unused.
        _ = item
        #if os(macOS)
        macSeekReadinessRevision &+= 1
        #endif
        if Self.isQueueExhaustion(
            liveCurrentItemIsNil: player.currentItem == nil,
            isPlaying: isPlaying,
            isLoadingNewEpisode: isLoadingNewEpisode,
            isAdvancingQueue: isAdvancingQueue
        ), !endOfActiveItemHandled {
            handlePlaybackCompleted()
        }
    }
    
    // MARK: - Queue Persistence

    private(set) var queueRestorationState: QueueRestorationState = .loading
    @ObservationIgnored var queueRestorationWaitObserver: (() -> Void)?
    @ObservationIgnored private var queueBootstrap: Task<Void, Error>?
    @ObservationIgnored private var queueBootstrapSelection: UInt64?
    @ObservationIgnored private var queueReadyActions: [@MainActor () -> Void] = []
    @ObservationIgnored private var queueWrite: Task<QueuePersistenceReceipt, Error>?
    @ObservationIgnored private var requestedQueueSnapshot: QueueSnapshot?
    @ObservationIgnored private var lastQueueReceipt: QueuePersistenceReceipt?
    @ObservationIgnored private var queueRevision: UInt64 = 0
    @ObservationIgnored private var queueSelectionRevision: UInt64 = 0
    @ObservationIgnored private var coldPreservingSelection: UInt64?
    @ObservationIgnored private var queueDiscoveryEvents: [String: UUID] = [:]
    @ObservationIgnored private var deferredQueueOperations: [@MainActor () -> Void] = []
    @ObservationIgnored private var replayingQueueOperations = false
    @ObservationIgnored private var replayingPlaybackGeneration: UInt64?
    /// The engine generation of a Play deferred while restoration was loading; `nil` once replayed or honoured.
    /// A failed restore withholds the saved queue, never the listener's Play: `play()` defers only while loading, and
    /// the `catch` in `beginQueueRestoration` honours a still-current deferred Play. Next, Previous and Up Next edits
    /// keep awaiting the bootstrap.
    @ObservationIgnored private var deferredPlayGeneration: UInt64?

    private func beginQueueRestoration() {
        guard queueBootstrap == nil else { return }
        let selection = queueBootstrapSelection ?? queueSelectionRevision
        queueBootstrapSelection = selection
        let store = queueSnapshotStore
        queueBootstrap = Task { [weak self] in
            do {
                let snapshot = try await store.load()
                try Task.checkCancellation()
                guard let self else { return }
                self.applyRestoredQueue(snapshot, selection: selection)
            } catch {
                guard let self else { throw error }
                self.queueRestorationState = .failed
                self.deferredQueueOperations.removeAll()
                self.logger.error("Queue restoration failed; preserving its file: \(String(describing: error), privacy: .public)")
                // A Play deferred while loading is still the listener's Play. Honour it only if nothing (a pause, a
                // stop, a newer selection) has superseded it since; a failed retry with no deferred Play does nothing.
                let deferredPlay = self.deferredPlayGeneration
                self.deferredPlayGeneration = nil
                if let deferredPlay, deferredPlay == self.playEpisodeGeneration {
                    self.logger.info("Queue restoration failed — honouring the deferred Play")
                    self.play()
                }
                throw error
            }
        }
    }

    func restoreQueue() async throws {
        beginQueueRestoration()
        guard let queueBootstrap else { return }
        try await QueueTaskWait.value(of: queueBootstrap)
    }

    func retryQueueRestoration() async throws {
        if queueRestorationState == .failed {
            queueBootstrap = nil
            queueRestorationState = .loading
        }
        try await restoreQueue()
    }

    func whenQueueReady(_ action: @escaping @MainActor () -> Void) {
        if queueRestorationState == .ready { action() }
        else { queueReadyActions.append(action) }
    }

    func awaitQueueRestoration() async throws {
        queueRestorationWaitObserver?()
        try await restoreQueue()
        try Task.checkCancellation()
    }

    /// Register synchronous UI commands in the order received, before any suspension.
    /// Replaying them while publication is suppressed prevents an intermediate loading queue from escaping.
    @discardableResult
    func deferQueueOperation(_ operation: @escaping @MainActor (AudioManager) -> Void) -> Bool {
        guard queueRestorationState != .ready, !replayingQueueOperations else { return false }
        if queueRestorationState == .loading {
            deferredQueueOperations.append { [weak self] in
                guard let self else { return }
                operation(self)
            }
        }
        return true
    }

    /// A later Pause, Stop or direct selection supersedes older deferred playback commands.
    /// Compare with the replay-start generation: a command's own engine invalidation must not
    /// invalidate another command already ordered behind it in the same synchronous FIFO.
    @discardableResult
    func deferPlaybackOperation(_ operation: @escaping @MainActor (AudioManager) -> Void) -> Bool {
        let generation = playEpisodeGeneration
        return deferQueueOperation { audio in
            guard audio.replayingPlaybackGeneration == generation else { return }
            operation(audio)
        }
    }

    /// Preserve the returned transition task's cancellation contract while bootstrap owns the queue.
    /// The synchronous task flag also covers cancellation before its handler has entered.
    private func deferPlaybackTransition(
        _ operation: @escaping @MainActor (AudioManager) -> Task<Void, Never>?
    ) -> Task<Void, Never>? {
        guard queueRestorationState != .ready, !replayingQueueOperations else { return nil }
        let cancellation = QueueCommandCancellation()
        let waiter = Task { [weak self] in
            await withTaskCancellationHandler {
                guard let self else { return }
                do { try await self.awaitQueueRestoration() }
                catch { cancellation.cancel() }
                // Cancellation may arrive after replay starts the child but before this waiter
                // resumes. Still join the child so its existing owned cleanup finishes once.
                await cancellation.transition?.value
            } onCancel: {
                cancellation.cancel()
            }
        }
        deferPlaybackOperation { audio in
            guard !waiter.isCancelled, !cancellation.isCancelled else { return }
            cancellation.install(transition: operation(audio))
        }
        return waiter
    }

    /// Register result-bearing UI commands in the same FIFO before the first await.
    /// A cancelled waiter never starts its deferred effect; restore failure propagates unchanged.
    func performQueueMutation<Value: Sendable>(_ operation: @escaping @MainActor () throws -> Value) async throws -> Value {
        try Task.checkCancellation()
        if queueRestorationState == .ready { return try operation() }
        let cancellation = QueueCommandCancellation()
        var outcome: Result<Value, Error>?
        return try await withTaskCancellationHandler {
            let deferred = deferQueueOperation { _ in
                guard !cancellation.isCancelled else { return }
                outcome = Result { try operation() }
            }
            if !deferred { return try operation() }
            try await awaitQueueRestoration()
            try Task.checkCancellation()
            guard let outcome else { throw CancellationError() }
            return try outcome.get()
        } onCancel: {
            cancellation.cancel()
        }
    }

    private func applyRestoredQueue(_ snapshot: QueueSnapshot?, selection: UInt64) {
        let hadDeferredWork = !deferredQueueOperations.isEmpty
        let liveSelectionWins = queueSelectionRevision != selection
        let hadPendingSave = queueDirty
        isRestoringQueue = true
        if let snapshot {
            queueRevision = snapshot.revision
            queueDiscoveryEvents = snapshot.discoveryEvents
            if !liveSelectionWins, var saved = snapshot.currentItem, !saved.isPlaylistSegment {
                if saved.isPrivateFeed == false { saved.isPrivateFeed = nil }
                currentItem = saved
                currentPosition = snapshot.position
                currentDuration = TimeInterval(saved.durationSeconds ?? 0)
                playbackEventTime = snapshot.playbackEventTime
                restoredUnplayed = RestoredClaim(id: saved.id, podcastUrl: saved.podcastUrl, savedStamp: playbackEventTime)
                positionAwaitsObservation = true
                heardSinceStart = snapshot.heardSinceStart
                updateNowPlayingInfo(for: saved)
            }
            queue = snapshot.queue.filter { row in
                guard let currentItem else { return true }
                return !matchesEpisodeSource(row, currentItem)
            }.map { saved in
                var saved = saved
                if saved.isPrivateFeed == false { saved.isPrivateFeed = nil }
                return saved
            }
            if liveSelectionWins, coldPreservingSelection == queueSelectionRevision,
               var saved = snapshot.currentItem, !saved.isPlayed, !saved.isPlaylistSegment,
               let currentItem, !matchesEpisodeSource(saved, currentItem) {
                if saved.isPrivateFeed == false { saved.isPrivateFeed = nil }
                let position = max(0, snapshot.position)
                saved.positionSeconds = position >= Double(Int.max) ? Int.max : Int(position)
                queue.removeAll { matchesEpisodeSource($0, saved) }
                queue.insert(saved, at: 0)
            }
            leftByNext = snapshot.leftByNext.intersection(queue.map(\.id))
        }
        coldPreservingSelection = nil
        let restoredQueueIdentity = queue.map(\.id)
        replayingQueueOperations = true
        replayingPlaybackGeneration = playEpisodeGeneration
        let commands = deferredQueueOperations
        deferredQueueOperations.removeAll()
        for command in commands { command() }
        deferredPlayGeneration = nil   // the replay above already ran (or superseded) it
        replayingPlaybackGeneration = nil
        replayingQueueOperations = false
        isRestoringQueue = false
        queueRestorationState = .ready
        scheduleFeedPrivacyResolution()
        if !queuePersistenceReadOnly {
            onQueueChanged?()
            if restoredQueueIdentity != queue.map(\.id)
                || (liveSelectionWins && snapshot?.queue.map(\.id) != queue.map(\.id)) {
                onQueueMembershipChanged?()
            }
        }
        if hadDeferredWork || hadPendingSave || liveSelectionWins { persistQueue() }
        let readyActions = queueReadyActions
        queueReadyActions.removeAll()
        for action in readyActions { action() }
    }

    private func captureQueueSnapshot(revision: UInt64) -> QueueSnapshot {
        let persisted = persistableCurrentItem
        var current = persisted.item
        let position = persisted.position.isFinite ? max(0, persisted.position) : 0
        current?.positionSeconds = Int(position)
        // A later removal or source replacement cannot leave exact receipt evidence for a row no longer saved.
        if queueDiscoveryEvents.keys.contains(where: { $0.hasPrefix("yourpods-discovery-sha256-v1:") }) {
            let persistedSources = Set((queue + [current].compactMap { $0 }).map { item in
                QueueDiscoveryEventReceipt.snapshotKey(feedURL: item.podcastUrl,
                    episodeGUID: item.id, audioURL: item.audioUrl)
            })
            queueDiscoveryEvents = queueDiscoveryEvents.filter { key, _ in
                !key.hasPrefix("yourpods-discovery-sha256-v1:") || persistedSources.contains(key)
            }
        }
        return QueueSnapshot(revision: revision, queue: queue, currentItem: current,
                             position: position, playbackEventTime: playbackEventTime,
                             heardSinceStart: heardSinceStart, leftByNext: leftByNext,
                             discoveryEvents: queueDiscoveryEvents)
    }

    /// Capture values on main. The actor encodes and atomically replaces the complete snapshot.
    private func persistQueue() {
        guard !queuePersistenceReadOnly, !isRestoringQueue else { return }
        guard queueRestorationState == .ready else { queueDirty = true; return }
        if let requestedQueueSnapshot,
           captureQueueSnapshot(revision: requestedQueueSnapshot.revision) == requestedQueueSnapshot,
           queueWrite != nil {
            if lastQueueReceipt?.revision == requestedQueueSnapshot.revision { queueDirty = false }
            return
        }
        queueDirty = true
        queueRevision &+= 1
        let snapshot = captureQueueSnapshot(revision: queueRevision)
        requestedQueueSnapshot = snapshot
        let previous = queueWrite
        let store = queueSnapshotStore
        queueWrite = Task { [weak self] in
            try await withTaskCancellationHandler {
                // Failed earlier revisions must not prevent a newer retry from reaching storage.
                do {
                    _ = try? await previous?.value
                    try Task.checkCancellation()
                    let receipt = try await store.write(snapshot)
                    let mirror = try await store.compatibilityMirror(for: receipt.revision)
                    try Task.checkCancellation()
                    self?.acceptQueueReceipt(receipt, snapshot: snapshot, mirror: mirror)
                    return receipt
                } catch {
                    if let self, self.queueRevision == snapshot.revision {
                        self.requestedQueueSnapshot = nil
                        self.logger.error("Queue persistence failed; keeping pending changes: \(String(describing: error), privacy: .public)")
                    }
                    throw error
                }
            } onCancel: {
                previous?.cancel()
            }
        }
    }

    private func persistCurrentItem() { persistQueue() }

    private func acceptQueueReceipt(_ receipt: QueuePersistenceReceipt, snapshot: QueueSnapshot, mirror: QueueLegacyState?) {
        guard !queuePersistenceReadOnly else { return }
        queueRevision = max(queueRevision, receipt.revision)
        if receipt.revision >= (lastQueueReceipt?.revision ?? 0) { lastQueueReceipt = receipt }
        if receipt.revision == snapshot.revision, let mirror {
            WriteInstrumentation.shared.recordDefaultsWrite(source: "queue")
            queueDefaults.set(mirror.queueData, forKey: Self.queueKey)
            queueDefaults.set(mirror.currentItemData, forKey: Self.currentItemKey)
            queueDefaults.set(mirror.position, forKey: Self.currentPositionKey)
            queueDefaults.set(mirror.playbackEventTime, forKey: Self.playbackEventTimeKey)
            queueDefaults.set(mirror.leftByNext.sorted(), forKey: Self.leftByNextKey)
            if let id = mirror.heardItemID {
                queueDefaults.set(["id": id, "seconds": mirror.heardSeconds] as [String: Any], forKey: Self.heardSinceStartKey)
            } else { queueDefaults.removeObject(forKey: Self.heardSinceStartKey) }
        }
        if receipt.revision != snapshot.revision {
            requestedQueueSnapshot = nil
        }
        if receipt.revision == snapshot.revision, queueRevision == receipt.revision,
           captureQueueSnapshot(revision: receipt.revision) == snapshot {
            queueDirty = false
        }
    }

    func flushQueuePersistence() async throws -> QueuePersistenceReceipt {
        try await awaitQueueRestoration()
        guard !queuePersistenceReadOnly else { throw QueuePersistenceError.readOnly }
        persistQueueToDisk()
        guard let writing = queueWrite else { throw QueuePersistenceError.invalidSnapshot }
        return try await withTaskCancellationHandler {
            let receipt = try await writing.value
            try Task.checkCancellation()
            return receipt
        } onCancel: { writing.cancel() }
    }

    /// Attach durable discovery proof only to the exact episode source already present in Up Next.
    /// Legacy GUID-only snapshot entries remain readable but can never satisfy this exact-source check.
    func recordDiscoveryEvents(_ events: Set<QueueDiscoveryEventReceipt>) throws {
        guard queueRestorationState == .ready, !events.isEmpty else {
            throw QueuePersistenceError.invalidSnapshot
        }
        for event in events {
            let isQueued = queue.contains { item in
                !item.isClipRow && item.id == event.episodeGUID && item.podcastUrl == event.feedURL
                    && item.audioUrl == event.audioURL
            }
            let isCurrentWithExistingReceipt = currentItem.map { item in
                item.id == event.episodeGUID && item.podcastUrl == event.feedURL && item.audioUrl == event.audioURL
                    && queueDiscoveryEvents[event.snapshotKey] == event.eventID
            } ?? false
            guard isQueued || isCurrentWithExistingReceipt else { throw QueuePersistenceError.invalidSnapshot }
        }
        for event in events where queue.contains(where: { item in
            !item.isClipRow && item.id == event.episodeGUID && item.podcastUrl == event.feedURL
                && item.audioUrl == event.audioURL
        }) { queueDiscoveryEvents[event.snapshotKey] = event.eventID }
    }

    /// Existing synchronous UI call sites request persistence; durability callers await the receipt above.
    func persistQueueToDisk() {
        guard !queuePersistenceReadOnly else { return }
        let latestPosition = player.currentTime().seconds
        if latestPosition.isFinite && latestPosition > 0 { currentPosition = latestPosition }
        persistQueue()
    }

    // MARK: - Queue Dirty Flag Test Helpers
    
    /// Test-only: check if queue is dirty.
    func testIsQueueDirty() -> Bool { queueDirty }
    
    /// Test-only: clear the dirty flag without persisting.
    func testClearQueueDirty() { queueDirty = false }
    
    /// Test-only: check whether the timer should persist (same logic as the timer body).
    func testShouldTimerPersist() -> Bool { queueDirty || isPlaying }
    
    // MARK: - Offline Rehydration
    
    /// Stored resolver for local file lookup — set by `rehydrateLocalFileUrls`
    /// and re-used by `attemptStreamRecovery` to check for local downloads.
    private var localFileResolver: ((QueueItem) -> URL?)?
    @ObservationIgnored var refreshLocalAudioSources: (@MainActor () async -> Void)?

    /// How long a load of an item known to be downloaded (`QueueItem.knownDownloaded`) waits for the
    /// local-file resolver on a cold start before it falls back to streaming.
    ///
    /// The resolver is installed by `rehydrateLocalFileUrls`, which the app calls from
    /// `download.whenReady`, i.e. after the download store's asynchronous repair finishes. A Play that
    /// lands before that has no way to find the file. One second covers the repair on an ordinary
    /// library; longer, the load streams as it always did and `rehydrateLocalFileUrls` re-evaluates a
    /// stream that failed. Playback never waits longer than this, and never at all for an item
    /// without the hint.
    static let localResolverWaitSeconds: TimeInterval = 1

    /// The wait itself, injectable so tests can park it or end it at once without sleeping.
    @ObservationIgnored var localResolverWait: @MainActor (TimeInterval) async -> Void = { seconds in
        try? await Task.sleep(for: .seconds(seconds))
    }

    /// Withdraw local-source authorization without stopping the already loaded asset.
    ///
    /// Called before any download mutation begins, and a mutation can only change the bytes of the
    /// episode it concerns: withdrawing every item's path for every mutation ended Mac live captions
    /// for the rest of an episode whenever an unrelated download started or finished (nothing
    /// re-attaches the path, and `MacTranscriptUIComposition.checkedInputSource` requires it).
    ///
    /// - Parameter guid: the episode being mutated. With it, only that episode's path is withdrawn
    ///   (the current item's whatever its policy; a queued verified-source item's). `nil` means the
    ///   scope is unknown (the store's bulk repair), so every verified-source path goes, whose
    ///   attached path is authority only while a proof stands. A legacy item's path is never
    ///   authority: the live proof equality in `checkedInputSource` already refuses it while proofs are
    ///   withdrawn, so an unknown scope leaves it alone.
    func invalidateLocalAudioAuthorization(forGuid guid: String? = nil) {
        func isMutated(_ item: QueueItem) -> Bool {
            if let guid { return item.id == guid }
            return item.localAudioResolutionPolicy == .verifiedSource
        }
        if let item = currentItem, item.localFileUrl != nil, isMutated(item) {
            currentItem?.localFileUrl = nil
        }
        // One write, and none when nothing carries a path: every assignment to an element of `queue`
        // is a full queue write (persist, Watch and CarPlay refresh, a Pro push), and a local path is
        // not a membership change.
        let withdrawn = queue.map { queued -> QueueItem in
            guard queued.localAudioResolutionPolicy == .verifiedSource, queued.localFileUrl != nil,
                  isMutated(queued) else { return queued }
            var queued = queued
            queued.localFileUrl = nil
            return queued
        }
        if withdrawn != queue { replaceQueueWithoutMembershipChange(withdrawn) }
    }
    
    /// Re-attach `localFileUrl` to queue items after a cold start.
    ///
    /// `QueueItem.localFileUrl` is intentionally not serialized (device-local paths
    /// are meaningless across devices). After `restoreQueue()`, all items have
    /// `localFileUrl = nil`. This method re-populates them from DownloadManager.
    ///
    /// - Parameter resolver: Closure mapping queue item → local file URL (or nil).
    func rehydrateLocalFileUrls(using resolver: @escaping (QueueItem) -> URL?) {
        if deferQueueOperation({ $0.rehydrateLocalFileUrls(using: resolver) }) { return }
        localFileResolver = resolver
        
        // Only an unloaded/restored current item can be reattached here. A loaded
        // stream keeps its actual source even if a matching download now exists.
        if let item = currentItem {
            let localUrl = resolver(item)
            if player.currentItem == nil, item.localAudioResolutionPolicy == .verifiedSource || localUrl != nil {
                self.currentItem?.localFileUrl = localUrl
            }
            // The hint follows the resolver even for a loaded stream, whose path is deliberately not
            // attached: the file exists, so the next cold start should wait for it. A GUID lookup that
            // finds nothing is authoritative; a verified-source miss only means there is no proof yet,
            // so the hint stays.
            if localUrl != nil, !item.knownDownloaded {
                self.currentItem?.knownDownloaded = true
            } else if localUrl == nil, item.localAudioResolutionPolicy == .legacyGUID, item.knownDownloaded {
                self.currentItem?.knownDownloaded = false
            }
        }
        
        // Rehydrate queue items: build the repaired queue once and write it once. This runs
        // from `download.whenReady`, after the Watch, CarPlay and Pro-push listeners are
        // installed, and every assignment to an element of `queue` is a full `queue` write:
        // persist, `onQueueChanged`, and a membership notification that schedules a Pro push.
        // Writing per element did all of that k times for k downloaded episodes, and the push
        // for a device-local path, which is not a membership change at all.
        let clipRowCount = queue.filter(\.isClipRow).count
        if clipRowCount > 0 { logger.info("⟦CLIPROW⟧ rehydrateLocalFileUrls: skipped \(clipRowCount) clip rows") }
        let repaired = queue.map { queued -> QueueItem in
            // A clip row is no episode: the resolver answers for episodes (GUID or verified source) and has
            // nothing to say about a clip id.
            guard !queued.isClipRow else { return queued }
            var queued = queued
            let localUrl = resolver(queued)
            if queued.localAudioResolutionPolicy == .verifiedSource || localUrl != nil {
                queued.localFileUrl = localUrl
            }
            if localUrl == nil, queued.localAudioResolutionPolicy == .legacyGUID {
                queued.knownDownloaded = false
            }
            return queued
        }
        if repaired != queue { replaceQueueWithoutMembershipChange(repaired) }

        // Loads that were waiting for this resolver (see `playEpisode`) can now make their decision.
        let waiting = localResolverWaiters
        localResolverWaiters = [:]
        for continuation in waiting.values { continuation.resume() }

        retryParkedStreamFromItsFile(using: resolver)
    }

    /// A first remote load that failed offline before the resolver existed parked in "offline, will
    /// retry" (`attemptStreamRecovery` found no resolver, so no local file): the loaded failed item
    /// is never reattached and the only other way back in is a disconnected-to-connected transition,
    /// which in a tunnel is minutes away. With the resolver in place and the file on disk, retry from
    /// the file now, exactly as connectivity returning would. Does nothing unless an error is
    /// pending, no retry is already running and no load is in flight, and the current item resolves.
    private func retryParkedStreamFromItsFile(using resolver: (QueueItem) -> URL?) {
        guard errorMessage != nil, !isRecovering, !isLoadingNewEpisode, let item = currentItem,
              Self.fileExists(resolver(item)) else { return }
        logger.info("Download store ready — retrying \(item.title) from its file instead of waiting for the network")
        errorMessage = nil
        recoveryAttempts = 0
        lastFailurePosition = nil
        attemptStreamRecovery()
    }

    private static func fileExists(_ url: URL?) -> Bool {
        guard let url else { return false }
        return FileManager.default.fileExists(atPath: url.path)
    }

    /// Loads parked in `awaitLocalFileResolver`, keyed so the bound can end exactly one of them.
    @ObservationIgnored private var localResolverWaiters: [UUID: CheckedContinuation<Void, Never>] = [:]

    /// Suspends until `rehydrateLocalFileUrls` installs the resolver, or `localResolverWaitSeconds`
    /// pass, whichever comes first. The bound is a task that ends the wait by id, so a resolver that
    /// never arrives costs a load exactly the bound.
    private func awaitLocalFileResolver() async {
        guard localFileResolver == nil else { return }
        let id = UUID()
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            localResolverWaiters[id] = continuation
            Task { [weak self] in
                await self?.localResolverWait(Self.localResolverWaitSeconds)
                self?.localResolverWaiters.removeValue(forKey: id)?.resume()
            }
        }
    }

    /// Fill in feed metadata a restored `QueueItem` snapshot is missing, from
    /// the local `Episode` row.
    ///
    /// Unlike `localFileUrl` above — deliberately not serialized, so nil for
    /// EVERY item after a cold start — these fields are serialized and are
    /// normally present. They are nil only when the snapshot was taken before
    /// this device knew them: `PlayerManager.mergePreservingLocalFields` ends
    /// its chain at `episode?.episodeDescription`, so a queue-sync or
    /// playback-adopt row for an episode with no local `Episode` twin yet
    /// persists them as nil, and nothing re-resolved them afterwards.
    ///
    /// The visible cost was chapters. `EpisodeDetailSheet` parses show-notes
    /// chapters from the live SwiftData `Episode`, but `ChapterCoordinator`
    /// reads `item.episodeDescription` off the queue item — so the browsing
    /// surface listed chapters while the PLAYER had none, for the whole
    /// episode (`onPositionChanged` never re-runs `load(for:)`, by design).
    ///
    /// FILL-ONLY-NILS, matching `mergePreservingLocalFields`'s
    /// `merged.x ?? localTwin?.x ?? episode?.x` precedence: a value already on
    /// the item was resolved on this device when the episode was enqueued and
    /// outranks the library row. This method must never clobber one.
    ///
    /// - Parameter resolver: Closure mapping episode GUID → the library's
    ///   feed metadata for it (or nil when no local `Episode` row exists).
    func rehydrateFeedMetadata(using resolver: @escaping (String) -> FeedMetadataSnapshot?) {
        if deferQueueOperation({ $0.rehydrateFeedMetadata(using: resolver) }) { return }
        func fill(_ item: inout QueueItem) -> Bool {
            guard let found = resolver(item.id) else { return false }
            let before = item
            item.episodeDescription = item.episodeDescription ?? found.episodeDescription
            item.chaptersUrl = item.chaptersUrl ?? found.chaptersUrl
            item.chaptersJSON = item.chaptersJSON ?? found.chaptersJSON
            item.transcriptUrl = item.transcriptUrl ?? found.transcriptUrl
            item.transcriptType = item.transcriptType ?? found.transcriptType
            return item != before
        }

        if var item = currentItem, fill(&item) {
            currentItem = item
            logger.info("Rehydrated feed metadata for current item: \(item.title)")
        }

        // One write (see `rehydrateLocalFileUrls`): per-element assignment was a full queue write each,
        // with a Pro push, for fields that are not membership.
        let clipRowCount = queue.filter(\.isClipRow).count
        if clipRowCount > 0 { logger.info("⟦CLIPROW⟧ rehydrateFeedMetadata: skipped \(clipRowCount) clip rows") }
        let filled = queue.map { queued -> QueueItem in
            // A clip row's id is not a feed guid: the snapshot lookup is for episode rows.
            guard !queued.isClipRow else { return queued }
            var item = queued
            guard fill(&item) else { return queued }
            logger.info("Rehydrated feed metadata for queue item: \(item.title)")
            return item
        }
        if filled != queue { replaceQueueWithoutMembershipChange(filled) }
    }
    
    // MARK: - Now Playing Info (Lock Screen / CarPlay)

    /// The playback rate to publish to Now Playing (CarPlay / lock screen).
    /// Real rate only when actually playing, not buffering, and with no
    /// error/offline message showing. `isPlaying` alone is not enough: it stays
    /// true through a paused-by-failure stall (which may never emit a rate=0 KVO),
    /// so the buffering/error flags are what force the screen to read paused —
    /// otherwise CarPlay shows a creeping "playing" progress bar under
    /// "No connection". Pure + static so the rule is unit-tested directly, without
    /// the MPNowPlayingInfoCenter round trip (whose NSNumber bridging makes the
    /// stored numeric type unreliable to read back).
    static func nowPlayingRate(isPlaying: Bool, isBuffering: Bool, errorMessage: String?, playbackRate: Float) -> Float {
        (isPlaying && !isBuffering && errorMessage == nil) ? playbackRate : 0.0
    }

    /// The state the Mac reports: `NowPlayingPlaybackStateRule` over this engine's state.
    private var currentNowPlayingPlaybackState: MPNowPlayingPlaybackState {
        NowPlayingPlaybackStateRule.state(hasItem: currentItem != nil, isPlaying: isPlaying,
                                          errorMessage: errorMessage)
    }

    /// Passes `state` to the Mac's sink when it differs from the last one passed.
    private func reportNowPlayingPlaybackState(_ state: MPNowPlayingPlaybackState) {
        guard let report = onNowPlayingPlaybackStateChanged, state != lastReportedPlaybackState else { return }
        lastReportedPlaybackState = state
        report(state)
    }

    private func updateNowPlayingInfo(for item: QueueItem) {
        // Bump the load token so any in-flight artwork load from a previous call
        // (or a previous episode) is dropped when it completes.
        nowPlayingLoadToken &+= 1
        let token = nowPlayingLoadToken
        let itemId = item.id

        // Merge text + timing into the LIVE dict so we never clobber position/
        // rate written by updateNowPlayingProgress / updateNowPlayingPlaybackState.
        var info = MPNowPlayingInfoCenter.default().nowPlayingInfo ?? [:]
        info[MPMediaItemPropertyTitle] = item.title
        info[MPMediaItemPropertyArtist] = nowPlayingStatusSubtitle
        info[MPMediaItemPropertyAlbumTitle] = item.podcastTitle
        info[MPNowPlayingInfoPropertyDefaultPlaybackRate] = Float(1.0)
        info[MPNowPlayingInfoPropertyPlaybackRate] = Self.nowPlayingRate(isPlaying: isPlaying, isBuffering: isBuffering, errorMessage: errorMessage, playbackRate: playbackRate)
        info[MPNowPlayingInfoPropertyElapsedPlaybackTime] = currentPosition
        info[MPMediaItemPropertyPlaybackDuration] = currentDuration

        #if os(iOS) || os(macOS)
        if #available(iOS 27, macOS 27, *) {
            // Captured playback/artwork tasks may hold an older privacy verdict.
            // Read only the current value snapshot; there is no I/O on this path.
            var identityItem = item
            if let current = currentItem, current.id == item.id, current.podcastUrl == item.podcastUrl {
                identityItem.isPrivateFeed = current.isPrivateFeed
                identityItem.authHeaders = current.authHeaders
            } else {
                identityItem.isPrivateFeed = nil
            }
            let identifiers = NowPlayingEntityIdentifiers.mediaPlayerIdentifiers(for: identityItem)
            if identifiers.isEmpty {
                info.removeValue(forKey: MPNowPlayingInfoPropertyAppEntityIdentifiers)
            } else {
                info[MPNowPlayingInfoPropertyAppEntityIdentifiers] = identifiers
            }
        }
        #endif

        // On episode change, drop the previous episode's artwork so the lock
        // screen / Dynamic Island doesn't keep showing the old image while the
        // new one loads. The displayed chapter is episode-scoped state too —
        // a new episode must not inherit the outgoing one's chapter index.
        if currentArtworkItemId != itemId {
            info[MPMediaItemPropertyArtwork] = nil
            currentArtworkChapterIndex = nil
        }
        publishNowPlayingInfo(info)
        reportNowPlayingPlaybackState(currentNowPlayingPlaybackState)

        let candidates = Self.artworkCandidates(for: item)
        let resolutionKey = ArtworkResolutionKey(itemID: itemId, candidates: candidates)
        if artworkResolutionKey != resolutionKey {
            cancelArtworkResolution()
        }

        // Skip the load if this episode's REAL artwork is already applied
        // (a placeholder should still be upgraded when a later update runs).
        if currentArtworkItemId == itemId, currentArtworkKind != .placeholder,
           info[MPMediaItemPropertyArtwork] != nil { return }

        // Seed the best already-cached artwork SYNCHRONOUSLY so the Now Playing
        // tile is never empty while the real image downloads. On a weak (not
        // absent) signal the async fetch below can hang for the request timeout;
        // without a seed CarPlay shows the system grey note the whole time. If
        // the episode's OWN art is already cached we're done — skip the fetch. A
        // logo/placeholder seed stays classified .placeholder so the async loop
        // can upgrade it to the episode art once that downloads.
        if let seed = Self.synchronousArtworkSeed(candidates: candidates,
                                                   cachedImageProvider: Self.cachedImageSynchronously) {
            let kind = Self.artworkKind(loadedUrl: seed.url, episodeArtworkUrl: item.artworkUrl)
            applyNowPlayingArtwork(seed.image, forItemId: itemId, token: token,
                                   kind: kind)
            if kind != .placeholder {
                cancelArtworkResolution()
                return
            }   // episode's own art already applied — skip the fetch
        } else {
            applyNowPlayingArtwork(NowPlayingPlaceholderArtwork.image,
                                   forItemId: itemId, token: token, kind: .placeholder)
        }

        // The current resolution already owns this exact item and ordered candidate list.
        // Its completion uses the newest metadata token, rather than the first caller's.
        if artworkResolutionKey == resolutionKey, artworkResolutionTask != nil {
            artworkResolutionEpisodeURL = item.artworkUrl
            return
        }

        let runID = UUID()
        artworkResolutionKey = resolutionKey
        artworkResolutionRunID = runID
        artworkResolutionEpisodeURL = item.artworkUrl
        artworkResolutionTask = Task { [weak self] in
            guard let self else { return }
            defer {
                // A superseded task must never clear its replacement.
                if self.artworkResolutionRunID == runID {
                    self.artworkResolutionTask = nil
                    self.artworkResolutionKey = nil
                    self.artworkResolutionRunID = nil
                    self.artworkResolutionEpisodeURL = nil
                }
            }
            for urlString in candidates {
                guard !Task.isCancelled else { return }
                if let image = await self.loadImage(from: urlString) {
                    guard !Task.isCancelled, self.artworkResolutionRunID == runID else { return }
                    self.applyNowPlayingArtwork(image, forItemId: itemId, token: self.nowPlayingLoadToken,
                                                kind: Self.artworkKind(loadedUrl: urlString, episodeArtworkUrl: self.artworkResolutionEpisodeURL))
                    return
                }
            }
            guard !Task.isCancelled, self.artworkResolutionRunID == runID else { return }
            self.applyNowPlayingArtwork(NowPlayingPlaceholderArtwork.image,
                                        forItemId: itemId, token: self.nowPlayingLoadToken,
                                        kind: .placeholder)
        }
    }

    /// Apply a loaded artwork image to the live now-playing dict, but only if
    /// the load is still current (newest token + same item). Centralizes the
    /// staleness guard so the async race is exercised by tests.
    ///
    /// `kind` has no default: this repo has a documented bug class where a
    /// defaulted parameter silently satisfies a call site with the wrong
    /// value (see SyncClient witness signatures) — every caller must state
    /// what it's applying rather than fall back to a guessed classification.
    private func applyNowPlayingArtwork(_ image: PlatformImage, forItemId itemId: String, token: Int, kind: NowPlayingArtworkKind) {
        // Drop the result if a newer update has happened or the item changed —
        // this is what stops a slow previous-episode load from winning the race.
        guard token == nowPlayingLoadToken, currentItem?.id == itemId else { return }
        // MediaPlayer calls this handler on its own queue, and its block is not NS_SWIFT_SENDABLE.
        // `@Sendable` stops the closure inheriting this class's main-actor isolation, whose Swift 6
        // runtime check traps off the main thread. The body only returns the captured image.
        let artwork = MPMediaItemArtwork(boundsSize: image.size) { @Sendable _ in image }
        // Merge into the live dict so we keep title/timing the progress observer
        // may have written since the load started.
        var live = MPNowPlayingInfoCenter.default().nowPlayingInfo ?? [:]
        live[MPMediaItemPropertyArtwork] = artwork
        // The system restarts its clock from every write, and ticks no longer refresh the stored elapsed time, so
        // carry the position and rate as they are now. Only where progress was already published.
        if live[MPNowPlayingInfoPropertyElapsedPlaybackTime] != nil {
            live[MPNowPlayingInfoPropertyElapsedPlaybackTime] = currentPosition
            live[MPNowPlayingInfoPropertyPlaybackRate] = Self.nowPlayingRate(isPlaying: isPlaying, isBuffering: isBuffering, errorMessage: errorMessage, playbackRate: playbackRate)
        }
        publishNowPlayingInfo(live)
        currentArtworkItemId = itemId
        currentArtworkKind = kind
        // os.Logger's `.auto` privacy defaults Bool interpolations to public but
        // String interpolations to private — the old `placeholder=\(isPlaceholder)`
        // (a Bool) logged in the clear; a naive `\(String(describing: kind))` would
        // render `kind=<private>` on device/release builds, silently degrading the
        // one marker used to diagnose artwork-flash regressions.
        logger.debug("⟦NOWPLAYING⟧ artwork applied for \(itemId) kind=\(String(describing: kind), privacy: .public)")
    }

    /// Monotonic counter identifying each chapter-artwork RESOLUTION attempt.
    /// Captured before `ChapterArtworkStore.image(forKey:)` runs, checked
    /// after it returns — the same bump-before/check-after shape
    /// `nowPlayingLoadToken` uses to protect `applyNowPlayingArtwork`'s
    /// async episode-art fetch.
    ///
    /// PRECONDITION, honestly stated: `image(forKey:)` has no `await` today,
    /// so nothing can bump this counter between the bump and the check —
    /// this guard cannot currently reject anything. It exists so that IF
    /// that lookup becomes async (its sibling `ChapterArtworkStore.store()`
    /// already documents needing to run off-main-thread for the identical
    /// reason), a call whose resolution is outlived by a newer one starts
    /// being dropped automatically, with no further change needed here. It
    /// does NOT protect against a caller wrapping the CALL to
    /// `applyChapterArtwork` itself in async indirection (e.g. a detached
    /// Task around a slow extraction) — that delay happens before this
    /// counter is ever touched, so it must be guarded at the call site
    /// instead (don't invoke this for a chapter that's no longer current).
    private var chapterArtworkGeneration = 0

    /// Show artwork for the chapter now playing, or revert to episode art
    /// when the chapter has none.
    ///
    /// Driven by the private chapter-boundary hook that `ChapterCoordinator.attach(to:)`
    /// installs (fired alongside `onChapterChanged`, not through it).
    /// Deliberately NOT keyed off chapter titles: Pocket Casts couples its
    /// lock-screen chapter artwork to a title-equality check, so disabling
    /// "Publish Chapter Titles" silently disables chapter artwork too.
    ///
    /// `forItemId` must identify the episode the CHAPTER ITSELF belongs to —
    /// the episode whose chapter list produced `key` — and it must be derived
    /// from state the caller owns about that chapter (in production,
    /// `ChapterCoordinator.loadedItemId`), never re-read from a live
    /// "who is playing right now" source.
    ///
    /// That distinction is the whole guard, not a stylistic preference. A
    /// caller that passes `currentItem?.id` makes this check a TAUTOLOGY:
    /// the comparison below re-reads the very same property, both reads land
    /// in one synchronous MainActor turn with no suspension between them, and
    /// the guard can then never reject anything. This branch has already been
    /// dead once for exactly that reason — see
    /// `ChapterCoordinator.attach(to:)`'s `chapterBoundaryHook` for the
    /// `playEpisode` window (`currentItem` advances to B while the outgoing
    /// episode's clock still drives position ticks against A's chapters) that
    /// slipped through while it was.
    ///
    /// Passed an id the caller genuinely owns, this rejects a call carrying a
    /// PREVIOUS episode's key after the user has switched episodes: without
    /// it, that call would resolve the old episode's image, bump
    /// `nowPlayingLoadToken` (killing the new episode's own in-flight
    /// artwork fetch), and apply the wrong episode's chapter art to the new
    /// episode's Now Playing entry. Unlike `chapterArtworkGeneration` above,
    /// this check is live today — a plain equality comparison needs no
    /// `await` to work — and
    /// `ChapterPlaybackWiringTests
    /// .test_boundaryCrossing_afterCurrentItemAdvanced_doesNotPaintStaleChapterArtOntoTheNewEpisode`
    /// pins it through the real production wiring rather than by hand-passing
    /// a `forItemId` shape production cannot emit.
    ///
    /// Staleness by chapter index is deliberately NOT checked. An
    /// index-magnitude ratchet (`displayed > chapterIndex → drop`) looks like
    /// it would guard against a slow, late-arriving image from an earlier
    /// chapter — but it cannot distinguish that from a user legitimately
    /// scrubbing backward, which ALSO presents as a lower index:
    /// `ChapterCoordinator.updatePosition` recomputes the current chapter
    /// fresh from position on every call, so a backward seek's
    /// `chapterIndex` is exactly as "current" as a forward one. Rejecting on
    /// magnitude would leave a backward seek permanently stuck showing the
    /// highest chapter's art ever reached, for the rest of the episode.
    func applyChapterArtwork(key: String?, chapterIndex: Int?, forItemId itemId: String?) {
        guard let itemId, currentItem?.id == itemId else {
            // No target item was given, or it no longer matches who's
            // playing (a delayed call for an episode we've since switched
            // away from) — reject before doing any work. Only clear the
            // chapter index when there's truly no current item; a
            // mismatched-but-real current item has its OWN chapter state
            // that this stale call must not touch.
            if currentItem == nil {
                currentArtworkChapterIndex = nil
            }
            logger.debug("⟦NOWPLAYING⟧ dropped cross-episode chapter artwork for \(itemId ?? "nil", privacy: .public) current=\(self.currentItem?.id ?? "nil", privacy: .public)")
            return
        }

        guard let key, let chapterIndex else {
            // No art for this chapter — fall back to the episode's own artwork.
            currentArtworkChapterIndex = nil
            if currentArtworkKind == .chapter, let item = currentItem {
                // updateNowPlayingInfo's artwork upgrade guard skips the
                // reload whenever currentArtworkKind != .placeholder AND
                // artwork is already present — exactly the state chapter art
                // leaves us in. Reset the kind first, or this "restore" is a
                // silent no-op and the chapter image stays stuck on screen.
                currentArtworkKind = .placeholder
                updateNowPlayingInfo(for: item)
            }
            return
        }

        chapterArtworkGeneration &+= 1
        let generation = chapterArtworkGeneration

        guard let image = ChapterArtworkStore.image(forKey: key) else {
            // Evicted from cache — leave existing artwork alone rather than
            // blanking it; the key is re-derivable, so this just costs a
            // future re-extract, not a permanent loss.
            logger.debug("⟦NOWPLAYING⟧ chapter artwork unresolvable key=\(key)")
            return
        }

        guard generation == chapterArtworkGeneration, currentItem?.id == itemId else {
            logger.debug("⟦NOWPLAYING⟧ dropped stale chapter artwork resolution idx=\(chapterIndex)")
            return
        }

        currentArtworkChapterIndex = chapterIndex
        cancelArtworkResolution()
        nowPlayingLoadToken &+= 1
        applyNowPlayingArtwork(image, forItemId: itemId, token: nowPlayingLoadToken, kind: .chapter)
    }

    /// Ordered artwork URL candidates for Now Playing: episode art first, then
    /// the podcast logo. Deduped, nils dropped. Internal for unit testing.
    /// `nonisolated`: pure, and the watch queue payload builds off the main
    /// actor with the same chain so the two screens agree.
    nonisolated static func artworkCandidates(for item: QueueItem) -> [String] {
        var seen = Set<String>()
        return [item.artworkUrl, item.fallbackArtworkUrl]
            .compactMap { $0 }
            .filter { seen.insert($0).inserted }
    }

    /// First candidate URL whose image is already cached (resolved synchronously
    /// by `cachedImageProvider`), returned with the image — or nil when none is
    /// cached (the caller then shows the branded placeholder). Pure + injectable
    /// so the seed choice is unit-tested without MPNowPlayingInfoCenter or disk
    /// I/O. Candidate order is the caller's (episode art before podcast logo).
    static func synchronousArtworkSeed(
        candidates: [String],
        cachedImageProvider: (String) -> PlatformImage?
    ) -> (image: PlatformImage, url: String)? {
        for urlString in candidates {
            if let image = cachedImageProvider(urlString) {
                return (image, urlString)
            }
        }
        return nil
    }

    /// Classify a loaded artwork image. Chapter art is identified by the
    /// `chapterart:` cache-key namespace (`ChapterArtworkStore.cacheKey`)
    /// rather than a URL — it never equals `episodeArtworkUrl`, so that check
    /// must run first or chapter art would fall through and be misclassified
    /// as an upgradeable placeholder. Otherwise, only the episode's OWN art is
    /// "real"; the podcast-logo fallback (or a nil episode-art URL) stays a
    /// placeholder so a later update can still upgrade to the episode art
    /// once it downloads.
    static func artworkKind(loadedUrl: String, episodeArtworkUrl: String?) -> NowPlayingArtworkKind {
        if loadedUrl.hasPrefix("chapterart:") { return .chapter }
        return loadedUrl == episodeArtworkUrl ? .episode : .placeholder
    }

    /// Synchronous cache probe used to seed Now Playing artwork immediately, before the async load runs.
    ///
    /// Memory only (`NSCache`): a pointer read. The disk cache is deliberately not consulted here. A disk read plus an
    /// ImageIO decode on the calling (main) thread is exactly what this seed must never cost, and the async load
    /// below finds the same file milliseconds later, off the main actor. After a cold launch the surface may show
    /// the branded placeholder for that moment ("seed from memory only").
    static func cachedImageSynchronously(_ urlString: String) -> PlatformImage? {
        ImageCacheStore.shared.cache.object(forKey: urlString as NSString)
    }

    /// Bounded request timeout (seconds) for Now Playing artwork fetches: a weak
    /// (not absent) signal must not hang the fetch for the OS default ~60s while
    /// it holds the artwork load token. The synchronous seed covers the visual
    /// gap; this just bounds the straggler.
    static let artworkFetchTimeout: TimeInterval = 8

    /// URLRequest for an artwork fetch, bounded by `artworkFetchTimeout`.
    static func artworkRequest(for url: URL) -> URLRequest {
        var request = URLRequest(url: url)
        request.timeoutInterval = artworkFetchTimeout
        request.applyYourPodsUserAgent()
        return request
    }

    /// Writes of the Now Playing dictionary, for the test that pins the tick's write rate.
    @ObservationIgnored private var nowPlayingInfoWriteCount = 0

    /// The one write path to `MPNowPlayingInfoCenter`'s dictionary.
    ///
    /// It also records what the system was just told (`publishedNowPlayingProgress`), read back from the dictionary
    /// itself, so every writer moves the tick's baseline with no call of its own: the system restarts its own
    /// extrapolation from each write, whatever wrote it. It does not read the clock: the tick dates the write
    /// (`publishNowPlayingProgressIfDrifted`), so a load or an adopt that publishes reads no time it did not before.
    private func publishNowPlayingInfo(_ info: [String: Any]?) {
        nowPlayingInfoWriteCount += 1
        MPNowPlayingInfoCenter.default().nowPlayingInfo = info
        if let elapsed = (info?[MPNowPlayingInfoPropertyElapsedPlaybackTime] as? NSNumber)?.doubleValue,
           let rate = (info?[MPNowPlayingInfoPropertyPlaybackRate] as? NSNumber)?.floatValue {
            let duration = (info?[MPMediaItemPropertyPlaybackDuration] as? NSNumber)?.doubleValue
            publishedNowPlayingProgress = (elapsed, rate, duration, nil)
        } else {
            publishedNowPlayingProgress = nil
        }
    }

    /// The elapsed time, rate and duration last written to Now Playing, and when. `nil` when the dictionary is
    /// cleared or does not carry them, which makes the next tick publish.
    /// `at` is `nil` until a tick dates it.
    @ObservationIgnored private var publishedNowPlayingProgress: (elapsed: TimeInterval, rate: Float, duration: TimeInterval?, at: Date?)?

    /// The periodic tick's Now Playing update (a hot path, about twice a second). The system extrapolates elapsed
    /// time from the last published elapsed time and rate, so a tick rewrites the dictionary only when the system's
    /// picture is wrong: the position is more than a second from where that extrapolation puts it, or the rate or
    /// duration it was told has changed. Seeks, rate and buffering changes publish on their own.
    private func publishNowPlayingProgressIfDrifted() {
        let tickTime = now()
        if let published = publishedNowPlayingProgress {
            // A write made outside the tick is dated by the first tick after it, at most half a second late.
            let publishedAt = published.at ?? tickTime
            if published.at == nil { publishedNowPlayingProgress?.at = tickTime }
            let rate = Self.nowPlayingRate(isPlaying: isPlaying, isBuffering: isBuffering, errorMessage: errorMessage, playbackRate: playbackRate)
            let expected = published.elapsed + Double(published.rate) * tickTime.timeIntervalSince(publishedAt)
            if abs(currentPosition - expected) <= 1, rate == published.rate, currentDuration == published.duration { return }
        }
        updateNowPlayingProgress()
        publishedNowPlayingProgress?.at = tickTime
    }

    private func updateNowPlayingProgress() {
        guard var info = MPNowPlayingInfoCenter.default().nowPlayingInfo else { return }
        info[MPNowPlayingInfoPropertyElapsedPlaybackTime] = currentPosition
        info[MPMediaItemPropertyPlaybackDuration] = currentDuration
        info[MPNowPlayingInfoPropertyPlaybackRate] = Self.nowPlayingRate(isPlaying: isPlaying, isBuffering: isBuffering, errorMessage: errorMessage, playbackRate: playbackRate)
        publishNowPlayingInfo(info)
    }
    
    private func updateNowPlayingPlaybackState() {
        reportNowPlayingPlaybackState(currentNowPlayingPlaybackState)
        guard var info = MPNowPlayingInfoCenter.default().nowPlayingInfo else { return }
        // Show rate=0 when buffering so CarPlay doesn't display a "playing" state
        // while no audio is actually flowing (e.g., during initial connection or stall)
        info[MPNowPlayingInfoPropertyPlaybackRate] = Self.nowPlayingRate(isPlaying: isPlaying, isBuffering: isBuffering, errorMessage: errorMessage, playbackRate: playbackRate)
        info[MPNowPlayingInfoPropertyElapsedPlaybackTime] = currentPosition
        publishNowPlayingInfo(info)
    }
    
    private func clearNowPlayingInfo() {
        nowPlayingRelevance?.clear()
        cancelArtworkResolution()
        nowPlayingLoadToken &+= 1   // drop any in-flight artwork load
        currentArtworkItemId = nil
        currentArtworkChapterIndex = nil
        // No artwork is applied once cleared, so the reset state is .placeholder
        // (upgradeable) rather than .episode — matches the stored property's
        // own default. Unobservable today: currentArtworkItemId is also nil
        // here, so the compound guard in updateNowPlayingInfo (which requires
        // currentArtworkItemId == itemId) never reaches this value regardless.
        currentArtworkKind = .placeholder
        publishNowPlayingInfo(nil)
        reportNowPlayingPlaybackState(.stopped)
    }
    
    // MARK: - Image Loading (for Now Playing artwork)

    /// The I/O behind one Now Playing artwork load. Injectable so a test can see which thread each step runs on and
    /// feed it a cold cover without a network; production uses `.live`.
    struct NowPlayingArtworkIO: Sendable {
        /// Disk cache lookup, ImageIO-bounded (`ImageCacheStore.loadFromDisk`).
        var diskImage: @Sendable (String) -> PlatformImage?
        /// The network fetch (`artworkRequest`: 8 s bound), or nil on any failure.
        var download: @Sendable (URL) async -> Data?
        /// Decode network bytes using the same bounded ImageIO path as production.
        var decode: @Sendable (Data) -> PlatformImage? = {
            ImageCacheStore.downsampledImage(from: $0, maxPixelSize: ImageCacheStore.maxPixelSize)
        }
        /// Persists the received bytes untouched (`ImageCacheStore.saveDataToDisk`).
        var saveRawBytes: @Sendable (Data, String) -> Void

        static let live = NowPlayingArtworkIO(
            diskImage: { ImageCacheStore.shared.loadFromDisk(key: $0) },
            download: { url in
                do {
                    return try await URLSession.shared.data(for: AudioManager.artworkRequest(for: url)).0
                } catch {
                    return nil
                }
            },
            saveRawBytes: { ImageCacheStore.shared.saveDataToDisk($0, key: $1) })
    }

    @ObservationIgnored var artworkIO = NowPlayingArtworkIO.live

    /// Disk, then network, then decode: none of it on the main actor.
    ///
    /// A cold 3000 x 3000 cover used to be decoded in full (`UIImage(data:)`), inserted into the shared cache at cost
    /// 0, then JPEG re-encoded and written atomically, all on the main thread, from a locked phone or CarPlay. Now the
    /// decode is ImageIO's bounded thumbnail decode (never a full-resolution bitmap), the disk write is the received
    /// bytes as they are (no decode and re-encode; `loadFromDisk` bounds every later read), and the caller does only
    /// the NSCache insert and the apply. A response that does not decode is not written, so an HTML error page never
    /// lands in the disk cache.
    nonisolated static func fetchArtwork(urlString: String, io: NowPlayingArtworkIO) async -> PlatformImage? {
        guard !Task.isCancelled else { return nil }
        let disk = io.diskImage(urlString)
        guard !Task.isCancelled else { return nil }
        if let disk { return disk }
        guard let url = URL(string: urlString), !Task.isCancelled,
              let data = await io.download(url), !Task.isCancelled,
              let image = io.decode(data),
              !Task.isCancelled else { return nil }
        io.saveRawBytes(data, urlString)
        guard !Task.isCancelled else { return nil }
        return image
    }

    private func loadImage(from urlString: String) async -> PlatformImage? {
        guard !Task.isCancelled else { return nil }
        let key = urlString as NSString
        // Memory: a pointer read, fine on the main actor.
        if let cached = ImageCacheStore.shared.cache.object(forKey: key) { return cached }
        let io = artworkIO
        let ioTask = Task.detached(priority: .userInitiated) {
            await Self.fetchArtwork(urlString: urlString, io: io)
        }
        let image = await withTaskCancellationHandler {
            await ioTask.value
        } onCancel: {
            ioTask.cancel()
        }
        guard !Task.isCancelled, let image else { return nil }
        // With a cost: an entry at the default cost 0 can never be evicted by `totalCostLimit`.
        ImageCacheStore.shared.cache.setObject(image, forKey: key, cost: ImageCacheStore.decodedByteCost(of: image))
        return image
    }

    // MARK: - Testable Queue Logic
    
    /// Synchronous helper that mirrors the queue-manipulation portion of `playEpisode`.
    /// Used by unit tests to validate preserve/switch logic without AVPlayer side effects.
    func testablePreserveAndSwitch(to item: QueueItem, preserveCurrent: Bool) {
        if preserveCurrent, let previous = currentItem, previous.id != item.id, !previous.isPlayed {
            // Remove any existing instances first to prevent duplicates
            queue.removeAll { $0.id == previous.id }
            queue.insert(previous, at: 0)
        }
        currentItem = item
        currentPosition = 0   // Reset — mirrors playEpisode's reset
        currentDuration = 0   // Reset — mirrors playEpisode's reset
        queue.removeAll { $0.id == item.id }
    }
    
    /// Test helper: directly set queue contents for scenarios requiring abnormal states
    /// (e.g., simulating duplicates from sync or restore bugs).
    func testableSetQueue(_ items: [QueueItem]) {
        queue = items
    }

    /// Test helper: the URL of the asset `AVQueuePlayer` is actually loaded with.
    ///
    /// The invariant that matters after a load is that `currentItem` names the episode the
    /// player is really holding. Everything downstream — the mini player, progress writes,
    /// the now-playing push — trusts `currentItem` alone, so a disagreement between the two
    /// is silent: the audio is one episode and every recorded side effect is another's.
    /// Reading the asset URL is the only way to assert the pair rather than a proxy for it.
    func testableLoadedAssetUrl() -> String? {
        (player.currentItem?.asset as? AVURLAsset)?.url.absoluteString
    }

    /// Test helper: put a playable item into the engine without a load, so a test that pins the
    /// session mechanics of `play()` (activation thread, synchronous post-conditions, the re-kick) has
    /// something for it to start. `play()` with nothing loaded, current or queued is a no-op by design,
    /// and those tests are about the session, not about that. Not a state `playEpisode` produces (it
    /// assigns `currentItem` first).
    func testableInsertPlayerItem(_ url: URL) {
        player.insert(AVPlayerItem(url: url), after: nil)
    }
    
    /// Test helper: mirrors the position-resume logic from `playEpisode` without AVPlayer.
    /// Computes `targetPosition = initialPosition ?? item.positionSeconds`, applies it to
    /// `currentPosition`, and handles skipIntro — exactly matching the production path.
    /// Returns the computed targetPosition for assertion.
    @discardableResult
    func testablePlayEpisodePositionResume(_ item: QueueItem, initialPosition: TimeInterval? = nil) -> TimeInterval {
        // Mirror playEpisode: reset, then compute target
        currentItem = item
        currentPosition = 0
        currentDuration = 0
        queue.removeAll { $0.id == item.id }
        
        let targetPosition = initialPosition ?? Double(item.positionSeconds)
        if targetPosition > 0 {
            currentPosition = targetPosition
        }
        
        // Update instance-level skip/speed vars from the QueueItem (mirrors production playEpisode)
        skipIntroSeconds = item.skipIntroSeconds
        skipOutroSeconds = item.skipOutroSeconds
        playbackRate = item.playbackSpeed
        
        // Skip intro if configured
        let effectiveSkipIntro = item.skipIntroSeconds > 0 ? item.skipIntroSeconds : skipIntroSeconds
        if effectiveSkipIntro > 0, targetPosition < Double(effectiveSkipIntro) {
            currentPosition = Double(effectiveSkipIntro)
        }
        
        return targetPosition
    }
    
    /// Test seam: the player's clock ticked at `seconds`, without needing a real
    /// `AVPlayer` to play that far. Calls the SAME method the periodic time
    /// observer calls, so a test that simulates playback cannot record something
    /// production would not.
    ///
    /// `engineIsRunning` is what the observer passes as `player.rate != 0`: pass
    /// `false` to stage a clock that moved with the engine stopped — a dead stream,
    /// or the seek `adoptRemotePosition` issues.
    func testableObservePlayerClock(_ seconds: TimeInterval, engineIsRunning: Bool = true) {
        recordObservedPlaybackTime(seconds, engineIsRunning: engineIsRunning)
    }

    /// Test seam: one full tick of the periodic time observer — the SAME body the
    /// observer runs once the item is ready, boundary rules (clip end, skip outro)
    /// included. Unlike `testableObservePlayerClock`, this can pause, advance or
    /// complete, exactly as production would at that position.
    func testablePlayerTick(_ seconds: TimeInterval, engineIsRunning: Bool = true) {
        handlePlayerTick(seconds, engineIsRunning: engineIsRunning)
    }

    /// Test seam: the periodic time observer's body for a clock reading that `item` produced.
    /// Unlike `testablePlayerTick`, this goes through the attribution check, so a test can
    /// stage a tick from the OUTGOING item during an episode switch. The observer's own
    /// `.readyToPlay` gate stays in the closure: a test has no way to ready a stand-in item.
    func testableDeliverPlayerClock(_ seconds: TimeInterval, from item: AVPlayerItem, engineIsRunning: Bool = true) {
        handlePlayerClock(seconds, engineIsRunning: engineIsRunning, from: item)
    }

    /// Test seam: the item that `playEpisode` most recently inserted into the player, i.e.
    /// the one whose events are attributed to `currentItem`.
    var testableActivePlayerItem: AVPlayerItem? { activePlayerItem }

    /// Test seam: a duration as the `\.duration` KVO's main-queue block delivers it: the real handler, with the item that
    /// published it. The KVO itself needs a real item to load before it fires, and its block can land at any later turn.
    func testableApplyPublishedDuration(_ seconds: TimeInterval, from item: AVPlayerItem) {
        applyPublishedDuration(seconds, from: item)
    }

    /// Test seam: a failure event as `AVPlayerItemFailedToPlayToEndTime` and the item status
    /// KVO deliver it: the real handler, with the item that reported it.
    func testableDeliverItemFailure(from item: AVPlayerItem?, error: Error) {
        handleItemFailure(from: item, error: error)
    }

    #if DEBUG
    /// Test seam: empty the engine, as `actionAtItemEnd = .advance` does when an item ends.
    func testableRemoveAllPlayerItems() { player.removeAllItems() }

    /// Test seam: an `isPlaybackLikelyToKeepUp` change as the KVO's main-queue block delivers it, with the item that
    /// reported it.
    func testableDeliverLikelyToKeepUp(from item: AVPlayerItem, likely: Bool) { handleLikelyToKeepUp(from: item, likely: likely) }

    /// Test seam: the `currentItem` KVO's main-queue block, the end-of-queue fallback. It decides on the live engine,
    /// so empty it first (`testableRemoveAllPlayerItems`).
    func testableDeliverCurrentItemChanged() { handleCurrentItemChanged(player.currentItem) }
    #endif

    /// Test seam: the REAL end-of-item handler, as `AVPlayerItemDidPlayToEndTime`
    /// delivers it. Not the `testableHandlePlaybackCompleted` mirror, which restates
    /// the flow and so cannot see a guard added to the production path.
    @discardableResult
    func testableDeliverEndOfItem() -> Task<Void, Never>? {
        handlePlaybackCompleted()
    }

    #if DEBUG
    /// Test seam: awaited inside `playEpisode`, immediately after the `await
    /// player.seek` that precedes the superseded-load guard. `nil` in production.
    ///
    /// It exists because that window cannot be entered deterministically from
    /// outside: a real seek resumes when AVFoundation resumes it, so a test that
    /// tries to slip a second `playEpisode` into it is a race that usually
    /// passes vacuously. Holding the load here makes the interleave exact.
    var testableSeekWindowHook: (@MainActor () async -> Void)?
    #endif

    /// Test seam: the transition flag the end-of-item guard reads. Exposed for
    /// read because "a superseded load cleared the flag the newer load owns" is
    /// only observable while that newer load is still in flight.
    var testableIsLoadingNewEpisode: Bool { isLoadingNewEpisode }

    /// Test seam: the asset URL of the item the engine is actually holding. The
    /// discriminator for "the UI says one episode and the audio is another" —
    /// `currentItem` cannot answer it, because it is assigned *before*
    /// `playEpisode`'s suspension points and the player is loaded after them.
    var testablePlayerItemUrl: URL? {
        (player.currentItem?.asset as? AVURLAsset)?.url
    }

    /// The queue-advance re-entry latch, for the one test that has to see it lowered.
    ///
    /// `hasReachedSkipOutroMark` reads it, so a latch left raised silently switches Skip
    /// Outro off for the rest of the process — a failure with no log line and no crash.
    var testableIsAdvancingQueue: Bool { isAdvancingQueue }

    /// Test helper: set position and duration without AVPlayer.
    func testableSetPlaybackState(position: TimeInterval, duration: TimeInterval) {
        currentPosition = position
        currentDuration = duration
    }
    
    /// Test helper: check whether the current state would be treated as a spurious completion.
    /// Reads the SAME computed property `handlePlaybackCompleted()` branches on — it no
    /// longer re-states the predicate, so it cannot drift away from the real guard.
    func testableIsSpuriousCompletion() -> Bool {
        return isSpuriousCompletion
    }
    
    /// Test helper: check whether skip outro would trigger at the current position.
    /// Reads the SAME computed property the periodic time observer branches on — it no
    /// longer re-states the predicate, so it cannot drift away from the real rule.
    /// (It used to, and that is how the missing outro-longer-than-episode guard shipped
    /// with every skip-outro test green.)
    func testableShouldSkipOutro() -> Bool {
        return hasReachedSkipOutroMark
    }
    
    /// Test helper: set the episode transition state.
    /// Allows tests to simulate the mid-transition window where sync should be blocked.
    func testableSetTransitionState(_ inTransition: Bool) {
        isLoadingNewEpisode = inTransition
    }

    /// Test seam: read/set the deferred playback rate (see `pendingPlaybackRate`).
    var testablePendingPlaybackRate: Float? {
        get { pendingPlaybackRate }
        set { pendingPlaybackRate = newValue }
    }

    /// Test seam: the engine's actual rate. Read the engine, not `isPlaying` —
    /// the flag is a KVO mirror updated asynchronously, so it lags a violation.
    var testablePlayerRate: Float { player.rate }

    /// Test seam: whether the 50 ms Trim Silence poll is scheduled.
    var testableTrimSilenceTimerIsRunning: Bool { trimSilenceTimer != nil }

    /// Test seam: one tick of the Trim Silence actuator — what the 50 ms poll runs.
    func testableApplyTrimSilenceRate() {
        applyTrimSilenceRate()
    }

    /// Test seam: has the loaded item genuinely reached `.readyToPlay`?
    /// AVQueuePlayer silently drops a rate set on an unready item, so a test that
    /// does not confirm this cannot observe whether a rate was applied at all.
    var testableCurrentItemIsReady: Bool { player.currentItem?.status == .readyToPlay }

    /// Test seam: run the `.readyToPlay` handler (applies any deferred rate).
    func testableHandleItemReadyToPlay() {
        handleItemReadyToPlay()
    }

    /// Test seam: how many times the Now Playing dictionary has been written.
    var testableNowPlayingInfoWriteCount: Int { nowPlayingInfoWriteCount }

    /// Test seam: drive the real now-playing metadata update.
    func testableUpdateNowPlayingInfo(for item: QueueItem) {
        updateNowPlayingInfo(for: item)
    }

    /// Test seam: drive the real progress-tick now-playing update. Private in
    /// production because it's called from the position-tracking timer/seek
    /// path, not from view code.
    func testableUpdateNowPlayingProgress() {
        updateNowPlayingProgress()
    }

    /// Test seam: drive the real playing/paused now-playing update (the rate sink's path).
    func testableUpdateNowPlayingPlaybackState() {
        updateNowPlayingPlaybackState()
    }

    /// Test seam: drive the real now-playing clear (the stop path).
    func testableClearNowPlayingInfo() {
        clearNowPlayingInfo()
    }

    /// Capture before cancellation to await the complete owned artwork run in tests.
    var testableArtworkResolutionTask: Task<Void, Never>? { artworkResolutionTask }
    var testableArtworkResolutionRunID: UUID? { artworkResolutionRunID }

    /// Test seam: the current now-playing load token (captured by artwork loads).
    var testableNowPlayingLoadToken: Int { nowPlayingLoadToken }

    /// Test seam: the episode id whose artwork is currently applied.
    var testableCurrentArtworkItemId: String? { currentArtworkItemId }

    /// Test seam: run the real artwork-apply path (with its staleness guard) as
    /// if an async image load had just completed. Defaults to `.episode` to
    /// reproduce the pre-refactor default (`isPlaceholder: Bool = false`,
    /// i.e. "real art") for existing callers that don't care which kind.
    func testableApplyNowPlayingArtwork(_ image: PlatformImage, forItemId itemId: String, token: Int, kind: NowPlayingArtworkKind = .episode) {
        applyNowPlayingArtwork(image, forItemId: itemId, token: token, kind: kind)
    }
    
    /// When set, `testableHandlePlaybackCompleted` uses this value instead of
    /// the stale `currentPosition` to simulate AVPlayer position refresh.
    /// Set to nil for the old behavior (stale position).
    var testableOverridePosition: TimeInterval? = nil
    
    /// Test helper: simulate the full handlePlaybackCompleted flow without AVPlayer.
    /// This mirrors the real auto-advance path: mark current as complete → pop next from queue
    /// → switch to it (resetting position/duration). Returns the completed item and the new current item.
    @discardableResult
    func testableHandlePlaybackCompleted() -> (completed: QueueItem?, next: QueueItem?) {
        guard !isAdvancingQueue, !isLoadingNewEpisode else { return (nil, nil) }
        
        // Duration guard (same as real handlePlaybackCompleted) — an episode
        // with duration 0 hasn't loaded yet and cannot have genuinely completed.
        guard currentDuration > 0 else { return (nil, nil) }
        
        // Position refresh (mirrors real code: player.currentTime().seconds)
        // In tests, use testableOverridePosition to simulate fresh AVPlayer position.
        if let override = testableOverridePosition {
            currentPosition = override
            testableOverridePosition = nil  // consume once
        }
        
        // Spurious completion guard — the SAME property real handlePlaybackCompleted
        // branches on, not a restatement of it.
        if isSpuriousCompletion {
            return (nil, nil)
        }

        // A clip or a playlist moment ends instead of the episode — the SAME function the
        // real path calls, so the two cannot drift (they did: this mirror missed both).
        if endOfItemEndsABound() {
            return (nil, nil)
        }
        
        isAdvancingQueue = true
        
        let completed = currentItem
        if let completed {
            fireEpisodeCompleted(completed, naturally: true)
        }
        
        guard let next = episodeNextWillPlay else {   // the real path's own predicate
            currentItem = nil
            currentPosition = 0
            currentDuration = 0
            isPlaying = false
            isAdvancingQueue = false
            return (completed, nil)
        }
        
        // Check if external code vetoes auto-advance (e.g., sleep timer "DriftOff Mode")
        if let shouldAdvance = shouldAutoAdvanceToNextEpisode, !shouldAdvance() {
            currentItem = nil
            currentPosition = 0
            currentDuration = 0
            isPlaying = false
            isAdvancingQueue = false
            return (completed, nil)
        }
        
        // What playEpisode's adoption does to Up Next, in miniature.
        queue = queue.filter { $0.id != next.id }

        if let outgoing = currentItem, outgoing.id != next.id {
            onItemWillChange?(outgoing)
            completeIfLeavingImpliesIt(outgoing)
        }

        // This mirrors what playEpisode does synchronously:
        completionFiredItemId = nil
        currentItem = next
        currentPosition = 0   // Critical: reset before any sync can fire
        currentDuration = 0   // Critical: reset before any sync can fire
        isLoadingNewEpisode = true
        
        // Fire the onItemChanged callback (which triggers syncPlaybackState in production)
        onItemChanged?(next)
        
        isLoadingNewEpisode = false
        isAdvancingQueue = false
        
        return (completed, next)
    }
    
    /// Test helper: simulate an audio session interruption.
    /// - Parameters:
    ///   - began: true for interruption began, false for ended.
    ///   - shouldResume: when began is false, whether the system indicates playback should resume.
    /// - Returns: Whether playback would resume (only meaningful when began == false).
    @discardableResult
    func testableHandleInterruption(began: Bool, shouldResume: Bool = false) -> Bool {
        if began {
            // Intent, not `isPlaying`: a stalling stream drives the rate observer
            // to false before the interruption arrives, and reading it there
            // would both skip the `pause()` (leaving a parked stream-recovery
            // retry to resume over the call) and record "wasn't playing", so
            // playback would never come back afterwards.
            //
            // Or the segment driver's: during a topic's jump the engine is paused on purpose and only the run knows
            // it is playing, so the pause below holds the run instead of letting the jump's last step start under the call.
            wasPlayingBeforeInterruption = playbackIsIntended
            if playbackIsIntended {
                pause()
                onEngineTransportEvent?(.interruptionBegan)
            }
            logger.info("Interruption began — wasPlaying: \(self.wasPlayingBeforeInterruption)")
            return false
        } else {
            let willResume = shouldResume && wasPlayingBeforeInterruption
            logger.info("Interruption ended — shouldResume: \(shouldResume), wasPlaying: \(self.wasPlayingBeforeInterruption), willResume: \(willResume)")
            if willResume {
                play()
                onEngineTransportEvent?(.interruptionResumed)
            } else if wasPlayingBeforeInterruption, !playbackIsIntended {
                // The pause at its start sticks. Booked now rather than at the start, which may resume by itself (Maps
                // voice prompts interrupt spoken audio every few minutes); the clock still holds that start's stamp.
                onEngineTransportEvent?(.interruptionEndedPaused)
            }
            wasPlayingBeforeInterruption = false
            return willResume
        }
    }

    // MARK: - Audio route changes (pause-on-unplug)

#if os(iOS)
    /// Pure decision: should an output-route change pause playback?
    ///
    /// `.oldDeviceUnavailable` is the only reason iOS fires when a route genuinely
    /// disappears (headphones pulled, Bluetooth/AirPlay device dropped). A legitimate
    /// output switch (headphones → AirPlay, one BT device → another) fires a different
    /// reason, so this returns `false` for every reason except `.oldDeviceUnavailable`
    /// and legitimate switches never pause.
    ///
    /// Guarded `#if os(iOS)`: `AVAudioSession.RouteChangeReason` is unavailable on macOS,
    /// and this file compiles into the `YourPodsMac` target (same pattern as every other
    /// `AVAudioSession` use in this file).
    static func routeChangeShouldPause(reason: AVAudioSession.RouteChangeReason) -> Bool {
        reason == .oldDeviceUnavailable
    }

    /// Testable core for route-change handling: pause only when the output route
    /// disappeared *while playing*. Never auto-resumes (matches Apple HIG / Apple Music /
    /// Overcast / Pocket Casts) — no `wasPlaying` capture, no resume path.
    /// - Returns: whether it paused.
    @discardableResult
    func testableHandleRouteChange(reason: AVAudioSession.RouteChangeReason) -> Bool {
        // Every parsed change refreshes the cached AirPlay flag — a silent
        // reroute (`.override`, `.routeConfigurationChange`, a handoff onto or
        // off AirPlay) is exactly what the trim-silence actuator and the
        // AirPlay diagnostics need to see, and none of those reasons pause.
        let wasAirPlay = outputRouteIsAirPlay
        outputRouteIsAirPlay = currentRouteIsAirPlay()
        if !AudioManager.routeChangeShouldPause(reason: reason) {
            // The pausing reason logs below; without this line every other
            // route change was invisible, and "the audio moved somewhere I
            // didn't ask" could not be diagnosed from a sysdiagnose.
            logger.info("Route change (reason: \(reason.rawValue)) — airPlay: \(wasAirPlay) → \(self.outputRouteIsAirPlay)")
        }
        // `wantsPlayback`, not `isPlaying`: when the route disappears while a
        // stalled stream is waiting out a recovery retry, the rate observer has
        // already zeroed `isPlaying`, and gating on it would let the retry resume
        // the episode on the built-in speaker.
        //
        // The segment driver's intent counts as playing too (see `testableHandleInterruption`): an unplug during a topic's
        // jump holds the run instead of letting the jump's last step start the part on the speaker.
        guard AudioManager.routeChangeShouldPause(reason: reason), playbackIsIntended else {
            return false
        }
        logger.info("Output route disappeared (reason: \(reason.rawValue)) — pausing")
        pause()
        onEngineTransportEvent?(.routeLost)
        return true
    }
#endif

    /// Test helper: drive `handlePlaybackError` — the guard that decides between
    /// another retry and terminal failure is only reachable through it.
    func testableHandlePlaybackError(_ error: Error) {
        handlePlaybackError(error)
    }

    /// Test helper: expose `attemptStreamRecovery()` for testing offline recovery behavior.
    func testableAttemptStreamRecovery() {
        attemptStreamRecovery()
    }
    
    /// Test helper: set recovery state for testing now-playing subtitle behavior.
    func setRecoveringForTest(_ value: Bool) {
        isRecovering = value
    }

    /// Test helper: the in-flight stream-recovery retry, so a test can await the
    /// exact `Task` production scheduled instead of guessing at a timeout.
    var pendingRecoveryTaskForTest: Task<Void, Never>? { recoveryTask }

    /// Test helper: is a recovery currently considered in flight?
    var isRecoveringForTest: Bool { isRecovering }

    /// Test helper: the retry budget spent so far. Read directly rather than
    /// through the `onPlaybackError` telemetry hook, which reports it only when a
    /// failure arrives — a test about who *owns* the budget has to be able to look
    /// at it between failures.
    var recoveryAttemptsForTest: Int { recoveryAttempts }

    /// Test helper: read/seed the playback *intent* flag. Tests cannot get at it
    /// through `isPlaying`, which the rate observer overwrites asynchronously.
    var wantsPlaybackForTest: Bool { wantsPlayback }
    func setWantsPlaybackForTest(_ value: Bool) { wantsPlayback = value }

    /// Test helper: seed whether the playhead is a snapshot nobody has heard (`positionAwaitsObservation`), for a state a
    /// test cannot reach without a load that finishes, which the simulator cannot complete at a non-zero position.
    func setPositionAwaitsObservationForTest(_ value: Bool) { positionAwaitsObservation = value }

    /// Test helper: seed what was heard of the current episode since it started (`heardSinceStart`), for a state that would
    /// otherwise take that many seconds of real playback.
    func setHeardSinceStartForTest(_ seconds: TimeInterval) { heardSinceStart = seconds }

    /// Test seam: read/set the consumed retry budget (see `recoveryAttempts`).
    var testableRecoveryAttempts: Int {
        get { recoveryAttempts }
        set { recoveryAttempts = newValue }
    }

    /// Test seam: how many times the engine has been asked to start
    /// (see `engineStartCount`).
    var testableEngineStartCount: Int { engineStartCount }

    /// Test seam: the retry cap, so tests assert against the shipped value
    /// instead of hardcoding a number that can drift from the backoff schedule.
    static var testableMaxRecoveryAttempts: Int { maxRecoveryAttempts }
    
    /// Computed subtitle for the Now Playing screen's artist field.
    /// Shows buffering/recovery/error status alongside the podcast name,
    /// visible on CarPlay Now Playing, Lock Screen, and Dynamic Island.
    ///
    /// Priority: buffering > error > recovery > normal
    var nowPlayingStatusSubtitle: String {
        guard let item = currentItem else { return "" }
        let podcastName = item.podcastAuthor ?? item.podcastTitle
        
        // Buffering takes highest priority — user sees "Connecting…"
        if isBuffering {
            return "Connecting… — \(podcastName)"
        }
        
        // Error message (recovery exhausted or offline)
        if let error = errorMessage {
            return "\(error) — \(podcastName)"
        }
        
        // Active recovery (between retries)
        if isRecovering {
            return "Reconnecting… — \(podcastName)"
        }
        
        // Normal state
        return podcastName
    }
    
    // MARK: - Audio Session Interruption
    
    #if os(iOS)
    private func handleAudioSessionInterruption(_ notification: Notification) {
        guard let userInfo = notification.userInfo,
              let typeValue = userInfo[AVAudioSessionInterruptionTypeKey] as? UInt,
              let type = AVAudioSession.InterruptionType(rawValue: typeValue) else {
            logger.warning("Received interruption notification with missing/invalid type")
            return
        }
        
        switch type {
        case .began:
            testableHandleInterruption(began: true)
            
        case .ended:
            let options = userInfo[AVAudioSessionInterruptionOptionKey] as? UInt ?? 0
            let shouldResume = AVAudioSession.InterruptionOptions(rawValue: options).contains(.shouldResume)
            
            // Small delay to let the audio session fully settle after Siri/phone call
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { [weak self] in
                self?.testableHandleInterruption(began: false, shouldResume: shouldResume)
            }
            
        @unknown default:
            logger.warning("Unknown audio session interruption type: \(typeValue)")
        }
    }

    /// Parses an `AVAudioSession.routeChangeNotification` and delegates to the
    /// testable core. Mirrors `handleAudioSessionInterruption(_:)`; already inside
    /// this file's `#if os(iOS)` region.
    private func handleRouteChange(_ notification: Notification) {
        guard
            let info = notification.userInfo,
            let rawReason = info[AVAudioSessionRouteChangeReasonKey] as? UInt,
            let reason = AVAudioSession.RouteChangeReason(rawValue: rawReason)
        else { return }
        testableHandleRouteChange(reason: reason)
    }
    #endif
}

// MARK: - The topic jump cue

extension AudioManager: UltraCuePlaying {
    /// Plays the topic jump's chime once and returns when it ends, is stopped, or cannot play.
    ///
    /// The cue is not playback: it runs on its own player, on the session already active, at 1× and outside
    /// `AudioEffectsTap`. It writes no Now Playing, sync or playback event, and it leaves `isPlaying`,
    /// `wantsPlayback`, the current item, the engine's rate and the recovery state alone. A second call
    /// while one plays stops the first.
    func playCue() async {
        stopCue()
        guard let backend = makeCueBackend() else {
            UltraChime.logger.info("⟦ULTRA⟧ cue: no chime to play")
            return
        }
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            cueBackend = backend
            cueContinuation = continuation
            let started = backend.start { [weak self, weak backend] in
                // A finish from a backend this manager has moved on from belongs to a cue that is over.
                guard let self, let backend, self.cueBackend === backend else { return }
                self.resumeCue()
            }
            if !started, cueBackend === backend {
                UltraChime.logger.info("⟦ULTRA⟧ cue: the chime could not start")
                resumeCue()
            }
        }
    }

    /// Ends a playing cue at once; its `playCue()` returns. Does nothing when no cue plays.
    func stopCue() {
        guard let backend = cueBackend else { return }
        backend.stop()
        resumeCue()
    }

    /// The one exit of a cue: forget its backend and resume whoever waits on it, once.
    private func resumeCue() {
        cueBackend = nil
        let continuation = cueContinuation
        cueContinuation = nil
        continuation?.resume()
    }
}

/// Shared between the nonisolated cancellation handler and the main-actor FIFO commit.
private struct QueueCommandCancellation: Sendable {
    private struct State: Sendable {
        var isCancelled = false
        var transition: Task<Void, Never>?
    }
    private let state = OSAllocatedUnfairLock(initialState: State())
    var isCancelled: Bool { state.withLock { $0.isCancelled } }
    var transition: Task<Void, Never>? { state.withLock { $0.transition } }

    func install(transition: Task<Void, Never>?) {
        let alreadyCancelled = state.withLock {
            $0.transition = transition
            return $0.isCancelled
        }
        if alreadyCancelled { transition?.cancel() }
    }

    func cancel() {
        let child = state.withLock {
            $0.isCancelled = true
            return $0.transition
        }
        // Task cancellation may invoke another handler; never call it under our lock.
        child?.cancel()
    }
}
