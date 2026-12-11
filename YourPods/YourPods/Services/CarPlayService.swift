import Foundation
#if canImport(CarPlay)
import CarPlay
#endif
import SwiftData
import os
import Observation
import Combine

/// Native CarPlay integration for YourPods.
/// Uses CPTemplateApplicationSceneDelegate pattern to talk directly
/// to the CarPlay framework and the AudioManager.

#if canImport(CarPlay)
@MainActor
final class CarPlayService: NSObject {
    static let shared = CarPlayService()
    
    private let logger = Logger(subsystem: "com.yourpods", category: "CarPlay")
    
    // Dependencies
    weak var podcastManager: PodcastManager?
    weak var playerManager: PlayerManager?
    weak var audioManager: AudioManager?
    var networkMonitor: NetworkMonitor?
    /// Owns chapter state for the currently playing item. Set by
    /// YourPodsApp alongside the other dependencies above — CarPlayService is
    /// a singleton (`static let shared`) and can't take constructor args, so
    /// property injection is the established pattern here (see the other
    /// `weak var`s). `ChapterCoordinator` is `@MainActor`, and so is this
    /// class (`@MainActor final class CarPlayService`), so reading
    /// `chapterCoordinator?.visibleChapters` below is already on the right
    /// actor — no `MainActor.run` needed.
    weak var chapterCoordinator: ChapterCoordinator?
    /// Read for `hidePlayedEpisodes` when building a podcast's episode list.
    /// Property-injected by `YourPodsApp` for the same reason as the others —
    /// this is a singleton and cannot take constructor arguments.
    weak var settingsManager: SettingsManager?
    /// Starts a countdown from the sleep-timer control's more-sheet row.
    /// Property-injected by `YourPodsApp` for the same reason as the others.
    weak var sleepTimerManager: SleepTimerManager?
    weak var autoSleepCoordinator: AutoSleepCoordinator?
    /// Told `true` on connect and `false` on disconnect. A connect can repeat (`didConnect` re-enters on deferred init).
    var connectionChanged: (@MainActor (Bool) -> Void)?

    // CarPlay state
    private var interfaceController: CPInterfaceController?
    var isConnected: Bool { interfaceController != nil }
    private var tabBarTemplate: CPTabBarTemplate?
    // Persisted per-tab list templates. Kept across `updateContent()`
    // calls so a content-only refresh can call `updateSections` on these SAME
    // instances instead of building fresh ones and resetting the root — see
    // `updateContent()` and `shouldRebuildRoot(old:new:)` below.
    private var nowPlayingTemplate: CPListTemplate?
    private var recentTemplate: CPListTemplate?
    private var podcastsTemplate: CPListTemplate?
    // The tab-bar structure last handed to the root template. Compared against
    // each new build via `shouldRebuildRoot` to decide whether `setRootTemplate`
    // is actually necessary this time.
    private var lastTabDescriptors: [CarPlayTabDescriptor] = []

    // Image cache. `ImageCacheStore.shared`'s disk cache is still the
    // fallback source of truth — critical for offline/low-network CarPlay, and
    // shared with the phone UI so artwork seen there is already available
    // here. `Self.thumbnailCache` below is a SEPARATE, CarPlay-only memory
    // cache: `ImageCacheStore.shared.cache` holds full-resolution images for
    // `CachedAsyncImage`'s phone-UI rendering, and storing CarPlay's small
    // (88px) thumbnails there would make the phone app render blurry
    // artwork — the reverse of the bug this file used to have (a CarPlay-only
    // NSCache that was wiped on every `didConnect`, losing artwork on
    // reconnect with nothing to fall back to). This one is never wiped on
    // connect, and a miss still falls through to the shared disk cache, so it
    // does not reintroduce that regression.
    private var inFlightArtworkFetches: [String: Task<UIImage?, Never>] = [:]

    // Debouncing
    private var debounceTimer: Timer?
    private var lastPodcastCount: Int = -1
    private var lastQueueCount: Int = -1
    private var lastRecentRowIDs: [PersistentIdentifier]?
    private var needsRecentRowCheck = false
    private var lastLibraryIdentity: CarPlayLibraryIdentity?
    private var lastRecentPreferences = RecentlyUpdatedFilter.Preferences()
    private var lastMediaItemId: String?
    /// Hash over the upcoming queue's ordered ids + positions. `nil`
    /// means "never computed" — same convention as `lastMediaItemId`. See
    /// `queueSignature(_:)` for why this exists and why it is never persisted.
    private var lastQueueSignature: Int?
    /// The ids of the current episode and Up Next at the last build; see `refreshPlan`.
    private var lastPlayerIDs: Set<String> = []
    /// The Now Playing surface at the last build; see `refreshPlan`.
    private var lastSurface = CarPlaySurface()
    private var suppressUpdates = false
    
    // Cancellables
    private var cancellables = Set<AnyCancellable>()
    
    private override init() { super.init() }
    
    // MARK: - Connection Lifecycle
    
    /// Maximum number of deferred init retries when dependencies aren't ready.
    private static let maxDeferredInitRetries = 5
    /// Counter for deferred init attempts.
    private var deferredInitRetries = 0

    /// The `onQueueChanged` handler that existed before this connect cycle
    /// wrapped it (e.g. YourPodsApp's Watch-sync closure), or `nil` if none
    /// was set. Stashed by `testableWireQueueChangedHandler()` so
    /// `testableUnwireQueueChangedHandler()` (called from `didDisconnect`)
    /// can restore it. Paired with `hasWrappedQueueChangedHandler`
    /// below — together they play the same double-wrap-guard role as
    /// `ChapterCoordinator.isAttached` (see its doc comment), but ALSO
    /// support unwinding: unlike `ChapterCoordinator.attach(to:)`, which
    /// runs exactly once for the app's lifetime, CarPlay connects and
    /// disconnects repeatedly across one process lifetime, so each cycle
    /// must both guard against a double-wrap AND undo its own wrap on the
    /// way out.
    private var preConnectQueueChangedHandler: (() -> Void)?
    /// True once `testableWireQueueChangedHandler()` has wrapped
    /// `onQueueChanged` for the current connect cycle; reset to false by
    /// `testableUnwireQueueChangedHandler()`. Guards a genuine second wire
    /// without an intervening unwire (e.g. two `didConnect` calls in a row)
    /// from wrapping the already-installed wrapper a second time.
    private var hasWrappedQueueChangedHandler = false

    func didConnect(interfaceController: CPInterfaceController) {
        logger.info("CarPlay connected")
        self.interfaceController = interfaceController
        autoSleepCoordinator?.carPlayDidConnect()
        connectionChanged?(true)
        interfaceController.delegate = self
        
        // Configure Now Playing template with 5 custom buttons
        updateCarPlayButtons()
        
        // Reset caches to force full refresh
        lastPodcastCount = -1
        lastQueueCount = -1
        lastRecentRowIDs = nil
        needsRecentRowCheck = false
        lastLibraryIdentity = nil
        lastRecentPreferences = .init()
        lastMediaItemId = nil
        lastQueueSignature = nil
        lastPlayerIDs = []
        // The persisted list templates (if any) belong to a PREVIOUS
        // CPInterfaceController — this one has never had setRootTemplate called
        // on it, so updateContent() must take the rebuild-root path rather than
        // calling updateSections on stale instances that were never attached here.
        nowPlayingTemplate = nil
        recentTemplate = nil
        podcastsTemplate = nil
        lastTabDescriptors = []

        // ── Deferred init: if dependencies aren't wired yet (race with app init),
        // retry every 0.5s up to maxDeferredInitRetries times. ──
        if self.podcastManager == nil || self.playerManager == nil || self.audioManager == nil {
            self.deferredInitRetries += 1
            if self.deferredInitRetries <= Self.maxDeferredInitRetries {
                self.logger.info("CarPlay dependencies not ready — deferring init (attempt \(self.deferredInitRetries)/\(Self.maxDeferredInitRetries))")
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [weak self] in
                    guard let self, let controller = self.interfaceController else { return }
                    self.didConnect(interfaceController: controller)
                }
                return
            } else {
                self.logger.warning("CarPlay dependencies still nil after \(Self.maxDeferredInitRetries) retries — proceeding with available state")
            }
        }
        self.deferredInitRetries = 0

        // Refresh when queue changes (reorder, add, remove). See
        // `testableWireQueueChangedHandler()` for why this is a separate
        // method rather than inline here.
        testableWireQueueChangedHandler()

        // Refresh buttons when rate or silence changes from phone side
        audioManager?.onPlaybackRateChanged = { [weak self] _ in
            self?.updateCarPlayButtons()
        }
        audioManager?.onSkipSilenceChanged = { [weak self] _ in
            self?.updateCarPlayButtons()
        }

        // seekToPreviousChapter/seekToNextChapter still need no onItemChanged
        // wrap of their own: they read chapterCoordinator?.visibleChapters
        // directly at the moment the user presses the button, well after
        // ChapterCoordinator.attach(to:) (wired once in YourPodsApp.init())
        // has resolved the current item. But button(for:)'s isEnabled is NOT
        // read live — it is baked into a CPNowPlayingButton the one time
        // updateCarPlayButtons() builds the row, and nothing previously
        // re-ran that when the current item (and therefore its chapters)
        // changed, so a default-visible nextChapter button could sit painted
        // for the PREVIOUS episode's chapter state. Refresh the
        // row on every chapter-boundary event — a cross-item switch, an
        // item-becomes-nil clear, and chapter-load completion all fire
        // through ChapterCoordinator's one choke point, setCurrentIndex.
        testableWireChapterChangedHandler()

        // The album-artist affordance must track ITEM identity, not
        // chapter-index transitions — see testableWireItemChangedHandler()'s
        // doc comment for why onChapterChanged above cannot be reused for
        // this and why onItemChanged is wired separately here.
        testableWireItemChangedHandler()

        // AFTER the retry gate on purpose: didConnect re-enters itself up to
        // five times while dependencies are still being wired, and there is
        // only ever one didDisconnect to balance it.
        testableRegisterNowPlayingObserver()

        // Play/pause, connectivity, buffering and library edges reach the tabs too, not only queue events.
        testableStartObservingSurface()

        updateContent()
    }

    func didDisconnect() {
        logger.info("CarPlay disconnected")
        interfaceController = nil
        autoSleepCoordinator?.carPlayDidDisconnect()
        connectionChanged?(false)
        debounceTimer?.invalidate()
        cancellables.removeAll()

        // Unwind the onQueueChanged wrap: restore whatever
        // handler existed before didConnect wrapped it (YourPodsApp's
        // Watch-sync closure, if one was set) instead of leaving CarPlay's
        // scheduleUpdate wrapper installed indefinitely. Left in place, the
        // NEXT didConnect would wrap the wrapper again — growing one extra
        // scheduleUpdate() layer per plug/unplug cycle with no bound for
        // the life of the process.
        testableUnwireQueueChangedHandler()

        // onPlaybackRateChanged/onSkipSilenceChanged are REPLACED (not
        // wrapped) by didConnect and have no other production assignment
        // today (only this file ever sets them) — nil them so a stale
        // CarPlay closure can't fire updateCarPlayButtons() against a
        // torn-down interfaceController after disconnect.
        audioManager?.onPlaybackRateChanged = nil
        audioManager?.onSkipSilenceChanged = nil
        // Same balance for the chapter-refresh wiring didConnect installs
        // above — onChapterChanged is a plain, overwritable consumer slot
        // (see its own doc comment on ChapterCoordinator), and no other
        // production site assigns it today, so clearing it here can't sever
        // anything else.
        testableUnwireChapterChangedHandler()

        // Balances testableWireItemChangedHandler() from didConnect above —
        // same unbounded-growth risk as the queue-changed unwind if left
        // unbalanced.
        testableUnwireItemChangedHandler()

        // Balances testableRegisterNowPlayingObserver() from didConnect — an
        // unbalanced observer would reproduce the exact growth bug the queue
        // handler's unwind above guards against, one extra add(self) per
        // plug/unplug cycle with no bound for the life of the process.
        testableUnregisterNowPlayingObserver()

        testableStopObservingSurface()

        // Release strongly-held CPListItems — they strongly capture
        // Episode/Podcast SwiftData models, pinning the subscription graph
        // while the car is disconnected. The per-tab nowPlayingTemplate/
        // recentTemplate/podcastsTemplate are ADDITIONAL strongly-held list
        // templates alongside tabBarTemplate (see their doc comments up by
        // `interfaceController`); all four hold CPListItems the same way,
        // so all four are released here — not just tabBarTemplate.
        tabBarTemplate = nil
        nowPlayingTemplate = nil
        recentTemplate = nil
        podcastsTemplate = nil
        lastTabDescriptors = []

        // deferredInitRetries is only zeroed on didConnect's success path
        // (after the dependency-readiness check below). If a connect
        // returns early with a retry pending (the `asyncAfter` branch) and
        // the car unplugs before that retry fires, the counter must not
        // leak into the next connection's retry budget — same
        // lifecycle-unwind family as the rest of this method.
        deferredInitRetries = 0

        // inFlightArtworkFetches is deliberately left running and NOT
        // cleared here: its Tasks close over only a URL string, an
        // `imageUrl`, and a `Logger` (a value type) — never an
        // Episode/Podcast SwiftData model, and never `self` beyond a `weak
        // item` in the completion continuation — so nothing here pins the
        // subscription graph the way the templates above do. Cancelling
        // would only discard near-complete, already-bounded (8s via
        // `AudioManager.artworkRequest`) work and work against the artwork
        // cache's explicit design goal that artwork survive a reconnect (see the
        // comment on `inFlightArtworkFetches`'s declaration, above).
    }

    // MARK: - Queue-changed handler wrap/unwrap

    /// Wraps `audioManager.onQueueChanged` so CarPlay's `scheduleUpdate()`
    /// fires alongside whatever handler was already installed (YourPodsApp's
    /// Watch-sync closure), instead of replacing it outright. Guarded by
    /// `hasWrappedQueueChangedHandler` so a genuine second wire without an
    /// intervening unwire — e.g. two `didConnect` calls in a row — does not
    /// wrap the already-installed wrapper a second time (which would fire
    /// `scheduleUpdate()` twice per queue change while still calling the
    /// original handler only once — see `CarPlayQueueHandlerLifecycleTests`
    /// for why that asymmetry is exactly the bug this guards against).
    ///
    /// A separate, non-`private` method (rather than inline in `didConnect`)
    /// purely as a test seam: `CPInterfaceController` has no public
    /// initializer outside the CarPlay framework, so a unit test cannot
    /// drive this indirectly by calling `didConnect`. Mirrors the
    /// `testableHandleInterruption` / `testableHandleRouteChange` pattern in
    /// `AudioManager` — called by production code AND directly by tests.
    ///
    /// Only sets `hasWrappedQueueChangedHandler` when `audioManager` is
    /// actually present. `didConnect` calls this even when its
    /// deferred-init retry budget has run out with dependencies still nil
    /// (the `else` branch at the dependency-readiness check, "proceeding
    /// with available state") — if the flag were set unconditionally, a
    /// later `didDisconnect` would believe a wrap is live and overwrite
    /// whatever `audioManager.onQueueChanged` holds by then (e.g.
    /// YourPodsApp's Watch-sync closure, assigned during composition-root
    /// init right after `audioManager` itself is) with the stash captured
    /// here — `nil`, since there was no `audioManager` to read a handler
    /// from — destroying it outright. Bookkeeping must only ever claim a
    /// wrap that genuinely happened.
    func testableWireQueueChangedHandler() {
        guard !hasWrappedQueueChangedHandler else {
            logger.debug("onQueueChanged already wrapped — skipping re-wrap (no intervening unwire)")
            return
        }
        guard let audioManager else {
            logger.debug("onQueueChanged wire skipped — audioManager not set yet")
            return
        }
        let existingHandler = audioManager.onQueueChanged
        preConnectQueueChangedHandler = existingHandler
        hasWrappedQueueChangedHandler = true
        audioManager.onQueueChanged = { [weak self] in
            existingHandler?()
            self?.scheduleUpdate()
        }
    }

    /// Restores whatever handler `testableWireQueueChangedHandler()`
    /// stashed before CarPlay wrapped it. A no-op if nothing is currently
    /// wrapped (e.g. `didDisconnect` firing without a preceding successful
    /// `didConnect`, or a wire call that found `audioManager` nil and
    /// deliberately left `hasWrappedQueueChangedHandler` false — see that
    /// method's doc comment). Exposed for the same test-seam reason as
    /// `testableWireQueueChangedHandler()` above.
    ///
    /// Does NOT defend against `audioManager` having been reassigned to a
    /// DIFFERENT instance between the wire and this unwire — restoring a
    /// stash captured from instance A onto instance B would be wrong, but
    /// is not a reachable production path: `audioManager` is set exactly
    /// once, in `YourPodsApp`'s composition-root init
    /// (`CarPlayService.shared.audioManager = audio`, right after the sole
    /// `AudioManager()` construction site), and never reassigned afterward.
    /// It is `weak`, so the only other way this property's value changes on
    /// its own is the referent deallocating — which drives it to `nil`, not
    /// to a different live instance, and the `nil` case is already handled
    /// safely by the optional-chained assignment below (a harmless no-op).
    func testableUnwireQueueChangedHandler() {
        guard hasWrappedQueueChangedHandler else { return }
        audioManager?.onQueueChanged = preConnectQueueChangedHandler
        preConnectQueueChangedHandler = nil
        hasWrappedQueueChangedHandler = false
    }

    // MARK: - Chapter-changed handler wire/unwire

    /// Wires `chapterCoordinator.onChapterChanged` to refresh the Now Playing
    /// row whenever playback crosses a chapter boundary — the fix for the
    /// stale `isEnabled` snapshot `button(for:)` bakes into each
    /// `CPNowPlayingButton` (see the comment at this method's call site in
    /// `didConnect()` for why a snapshot needs a refresh trigger at all).
    ///
    /// A plain assignment, never a wrap: `ChapterCoordinator.onChapterChanged`'s
    /// own doc comment establishes that overwriting it is harmless in both
    /// directions — the lock-screen chapter-artwork wiring
    /// `ChapterCoordinator.attach(to:)` installs rides a SEPARATE, private
    /// hook (`chapterBoundaryHook`) fired alongside this one, never through
    /// it, and no other production consumer assigns `onChapterChanged` today.
    ///
    /// A separate, non-`private` method (rather than inline in `didConnect`)
    /// purely as a test seam, matching `testableWireQueueChangedHandler()`
    /// above: `CPInterfaceController` has no public initializer outside the
    /// CarPlay framework, so a unit test cannot drive this indirectly by
    /// calling `didConnect`.
    func testableWireChapterChangedHandler() {
        chapterCoordinator?.onChapterChanged = { [weak self] _ in
            self?.updateCarPlayButtons()
        }
    }

    /// Clears the wiring `testableWireChapterChangedHandler()` installed —
    /// balances the rest of `didDisconnect()`'s CarPlay-only teardown so a
    /// stale closure can't fire `updateCarPlayButtons()` after disconnect.
    func testableUnwireChapterChangedHandler() {
        chapterCoordinator?.onChapterChanged = nil
    }

    // MARK: - Item-changed handler wire/unwire

    /// The `onItemChanged` handler that existed before this connect cycle
    /// wrapped it, or `nil` if none was set. Stashed by
    /// `testableWireItemChangedHandler()` so `testableUnwireItemChangedHandler()`
    /// (called from `didDisconnect`) can restore it — same wrap/unwrap
    /// contract as `preConnectQueueChangedHandler` above (see its doc
    /// comment for why restoring on every unwire, rather than just nilling,
    /// is what keeps repeated connect/disconnect cycles from growing an
    /// unbounded wrapper chain).
    private var preConnectItemChangedHandler: ((QueueItem?) -> Void)?
    /// True once `testableWireItemChangedHandler()` has wrapped
    /// `onItemChanged` for the current connect cycle; reset to false by
    /// `testableUnwireItemChangedHandler()`. Same double-wrap guard as
    /// `hasWrappedQueueChangedHandler` above.
    private var hasWrappedItemChangedHandler = false

    /// Refreshes the album-artist affordance on every current-item
    /// change — `onChapterChanged` above is the wrong trigger for THIS
    /// affordance: `ChapterCoordinator.setCurrentIndex` guards with `newIndex
    /// != currentIndex`, so a nil→nil switch — any chapterless episode, or
    /// one that hasn't yet crossed its first chapter boundary — fires
    /// nothing there, and that is the common case, not an edge one.
    /// `AudioManager.onItemChanged` fires unconditionally on every item
    /// change (`playEpisode` and the auto-advance path both call it
    /// directly, with no index-equality guard), so it is the one hook that
    /// can't miss an item switch the way `onChapterChanged` can. Chapter
    /// *availability* (the chapter buttons' own `isEnabled`, wired above)
    /// and item *identity* (this affordance) are different requirements —
    /// this wiring is additive, not a replacement for the chapter-changed
    /// wiring above.
    ///
    /// WRAPPED, never assigned — `onItemChanged` already has three
    /// consumers before CarPlay ever touches it: `PlayerManager.init` (the
    /// base assignment), `ChapterCoordinator.attach(to:)` (chapter loading +
    /// lock-screen chapter artwork), and `YourPodsApp` (Watch sync + this
    /// service's own `scheduleUpdate()`). A bare `audioManager?.onItemChanged
    /// = { … }` here would silently sever all three with no error. Mirrors
    /// `testableWireQueueChangedHandler()` above in every particular —
    /// existing handler runs FIRST, never dropped, and the previous value is
    /// stashed so `testableUnwireItemChangedHandler()` can restore it rather
    /// than leaving CarPlay's wrapper installed (and re-wrapped) forever
    /// across connect/disconnect cycles.
    func testableWireItemChangedHandler() {
        guard !hasWrappedItemChangedHandler else {
            logger.debug("onItemChanged already wrapped — skipping re-wrap (no intervening unwire)")
            return
        }
        guard let audioManager else {
            logger.debug("onItemChanged wire skipped — audioManager not set yet")
            return
        }
        let existingHandler = audioManager.onItemChanged
        preConnectItemChangedHandler = existingHandler
        hasWrappedItemChangedHandler = true
        audioManager.onItemChanged = { [weak self] item in
            existingHandler?(item)
            self?.updateCarPlayButtons()
        }
    }

    /// Restores whatever handler `testableWireItemChangedHandler()` stashed
    /// before CarPlay wrapped it. Same no-op-if-nothing-wrapped contract as
    /// `testableUnwireQueueChangedHandler()` above.
    func testableUnwireItemChangedHandler() {
        guard hasWrappedItemChangedHandler else { return }
        audioManager?.onItemChanged = preConnectItemChangedHandler
        preConnectItemChangedHandler = nil
        hasWrappedItemChangedHandler = false
    }

    // MARK: - Now Playing observer registration

    private var hasRegisteredNowPlayingObserver = false

    /// Registrations performed, for the idempotence test. `didConnect` can run
    /// up to six times against one `didDisconnect`, so "registered once" is the
    /// invariant, and a Bool alone cannot show a second call was refused.
    private(set) var testableObserverRegistrationCount = 0

    /// Internal, not private, for the same reason as `button(for:)` and
    /// `downsampledThumbnail`: `CPNowPlayingTemplate.shared` cannot be
    /// inspected from a unit-test host, so this is the seam.
    func testableRegisterNowPlayingObserver() {
        guard !hasRegisteredNowPlayingObserver else {
            logger.debug("Now Playing observer already registered — skipping duplicate")
            return
        }
        CPNowPlayingTemplate.shared.add(self)
        hasRegisteredNowPlayingObserver = true
        testableObserverRegistrationCount += 1
    }

    func testableUnregisterNowPlayingObserver() {
        guard hasRegisteredNowPlayingObserver else { return }
        CPNowPlayingTemplate.shared.remove(self)
        hasRegisteredNowPlayingObserver = false
    }

    // MARK: - Surface observation

    /// Subscriptions can be reassigned on a sync. Compare their identities along with the profile,
    /// folder revision, playback surface and preferences before scheduling an update.
    private struct ObservedSurface: Equatable {
        let surface: CarPlaySurface
        let libraryIdentity: CarPlayLibraryIdentity
        let recentPreferences: RecentlyUpdatedFilter.Preferences
        let libraryReloadCount: Int
    }

    private func currentLibraryIdentity(subscriptions: [Podcast]) -> CarPlayLibraryIdentity {
        .init(profileID: settingsManager?.activeProfileId ?? podcastManager?.activeProfileId,
              feedURLs: subscriptions.map(\.url),
              groupRevision: podcastManager?.groupLibraryRevision ?? 0)
    }

    /// Bumped by every start and stop, so a pending onChange from an earlier connection is dropped.
    private var surfaceObservationGeneration: UInt = 0
    private var isObservingSurface = false
    private var lastObservedSurface: ObservedSurface?

    /// The Now Playing surface as `buildNowPlayingTab` renders it, same precedence for the detail line.
    private func currentSurface() -> CarPlaySurface {
        let isConnected = networkMonitor?.isConnected
        let status = CarPlaySurface.Status.project(
            isBuffering: audioManager?.isBuffering == true,
            hasPlaybackError: audioManager?.errorMessage != nil,
            isConnected: isConnected
        )
        return CarPlaySurface(isPlaying: audioManager?.isPlaying ?? false,
                              isConnected: isConnected ?? true,
                              status: status)
    }

    /// Observe playback status, the library and Recently Updated preferences. These inputs do not
    /// move on the playback tick. `scheduleUpdate()` debounces each change.
    /// Called from `didConnect`; a second call replaces the first chain.
    func testableStartObservingSurface() {
        surfaceObservationGeneration &+= 1
        isObservingSurface = true
        lastObservedSurface = nil
        observeSurface(generation: surfaceObservationGeneration)
    }

    /// Ends the observation; a pending onChange is dropped. Called from `didDisconnect`.
    func testableStopObservingSurface() {
        surfaceObservationGeneration &+= 1
        isObservingSurface = false
        lastObservedSurface = nil
    }

    private func observeSurface(generation: UInt) {
        guard isObservingSurface, generation == surfaceObservationGeneration else { return }
        let observed = withObservationTracking {
            ObservedSurface(
                surface: currentSurface(),
                libraryIdentity: currentLibraryIdentity(subscriptions: podcastManager?.subscriptions ?? []),
                recentPreferences: settingsManager?.recentEpisodePreferences ?? .init(),
                libraryReloadCount: podcastManager?.libraryReloadCount ?? 0
            )
        } onChange: { [weak self] in
            Task { @MainActor [weak self] in self?.observeSurface(generation: generation) }
        }
        if let last = lastObservedSurface, last != observed {
            scheduleUpdate(recheckRecent: last.libraryReloadCount != observed.libraryReloadCount)
        }
        lastObservedSurface = observed
    }

    // MARK: - Content Updates

    /// Test seam: counts calls to `scheduleUpdate()`, incremented
    /// unconditionally at entry (before the `suppressUpdates` guard) so a
    /// test can observe how many times firing `audioManager.onQueueChanged`
    /// actually triggers CarPlay's own update pass. This is the one thing a
    /// naive count of the ORIGINAL handler's invocations cannot show: a
    /// growing wrap chain still calls the original handler exactly once per
    /// fire (see `CarPlayQueueHandlerLifecycleTests`) — what grows is how
    /// many times `scheduleUpdate()` fires per event.
    private(set) var scheduleUpdateInvocationCount = 0

    func scheduleUpdate(recheckRecent: Bool = false) {
        needsRecentRowCheck = needsRecentRowCheck || recheckRecent
        scheduleUpdateInvocationCount += 1
        guard !suppressUpdates else {
            logger.debug("Update suppressed during episode launch")
            return
        }
        // Use a longer debounce for queue reorders/updates to prevent UI jitter
        debounceTimer?.invalidate()
        debounceTimer = Timer.scheduledTimer(withTimeInterval: 0.8, repeats: false) { [weak self] _ in
            Task { @MainActor in
                self?.updateContent()
            }
        }
    }
    
    // MARK: - Root Template Structure

    /// A minimal, comparable description of one tab in the root `CPTabBarTemplate`
    /// — carries only the properties that determine the tab bar's own *structure*
    /// (a stable role id, title, and icon), never a tab's list *contents*
    /// (sections/items). See `shouldRebuildRoot(old:new:)` for why the split
    /// matters, and why this is a plain Swift struct rather than a real
    /// `CPListTemplate` reference.
    struct CarPlayTabDescriptor: Equatable {
        /// Stable role identity for this tab slot (e.g. "nowPlaying"),
        /// independent of its display title — a tab that swaps roles at the same
        /// position is a structural change even if the new role happens to reuse
        /// the old title.
        let id: String
        /// The tab's own chrome — `CPListTemplate.title`, which also serves as
        /// the tab bar label here since none of the three tabs set `tabTitle`
        /// separately.
        let title: String
        /// A stand-in for the tab's icon. This app sets `tabSystemItem` (a
        /// `CPTabBarSystemItem` enum), never a custom `tabImage`, so its raw
        /// value is what's captured; if a custom `tabImage` is ever adopted,
        /// this descriptor should capture that instead/as well.
        let imageName: String
    }

    /// True only when the *tab bar's own structure* differs between `old` and
    /// `new` — tab count, order, role identity, title, or icon. False for
    /// everything else, including any change to what's inside a tab's own list
    /// (a new episode row, a reordered queue, a different current-episode
    /// highlight) — those are exactly what `CPListTemplate.updateSections` can
    /// apply without ever touching the interface controller's template stack.
    ///
    /// Before this existed, `updateContent()` rebuilt a fresh `CPTabBarTemplate`
    /// and called `setRootTemplate` on every content change, which tears down
    /// whatever the user had pushed on top of the tab bar (Now Playing, an open
    /// episode list) — auto-advance or a background feed refresh mid-drive
    /// yanked the user back to the bare tab bar. `suppressUpdates` only
    /// ever covered CarPlay-initiated plays, never these paths.
    static func shouldRebuildRoot(old: [CarPlayTabDescriptor], new: [CarPlayTabDescriptor]) -> Bool {
        old != new
    }

    /// Builds the structural descriptor for a freshly-built tab template. `id`
    /// is supplied by the call site (not derived from the template) so tests
    /// never need a real `CPListTemplate` to exercise `shouldRebuildRoot`.
    private static func descriptor(id: String, for template: CPListTemplate) -> CarPlayTabDescriptor {
        CarPlayTabDescriptor(
            id: id,
            title: template.title ?? "",
            imageName: "system:\(template.tabSystemItem.rawValue)"
        )
    }

    /// What `updateContent()` built from, compared with what it sees now to decide which tabs to touch.
    /// Everything here is cheap to read; the episode table is deliberately not part of it.
    struct CarPlayContentInputs: Equatable {
        var subscriptionCount: Int
        var queueCount: Int
        var currentId: String?
        var queueSignature: Int
        /// The ids of the current episode and everything in Up Next.
        var playerIDs: Set<String>
        /// What the Now Playing row shows besides the queue: the playing indicator, the offline row and the
        /// "Connecting…" / "No connection" detail.
        var surface = CarPlaySurface()
        var recentPreferences = RecentlyUpdatedFilter.Preferences()
        var libraryIdentity: CarPlayLibraryIdentity?
    }

    struct CarPlayLibraryIdentity: Equatable {
        let profileID: String?
        let feedURLs: [String]
        let groupRevision: UInt
    }

    /// The Now Playing tab's state that no queue field carries.
    struct CarPlaySurface: Equatable {
        enum Status: Equatable {
            case normal, connecting, noConnection, playbackFailed

            static func project(isBuffering: Bool, hasPlaybackError: Bool, isConnected: Bool?) -> Self {
                if isBuffering { return .connecting }
                if hasPlaybackError { return isConnected == false ? .noConnection : .playbackFailed }
                return .normal
            }

            func subtitle(show: String) -> String {
                switch self {
                case .normal:
                    return show
                case .connecting:
                    return NowPlayingSubtitleCopy.framed(status: NowPlayingSubtitleCopy.connecting, show: show)
                case .noConnection:
                    return NowPlayingSubtitleCopy.framed(status: NowPlayingSubtitleCopy.noConnection, show: show)
                case .playbackFailed:
                    return NowPlayingSubtitleCopy.framed(status: NowPlayingSubtitleCopy.playbackFailed, show: show)
                }
            }
        }
        var isPlaying = false
        var isConnected = true
        var status: Status = .normal
    }

    /// Which tabs `updateContent()` must rebuild, and whether it still has to read Recently Updated
    /// just to find out.
    struct CarPlayRefreshPlan: Equatable {
        var nowPlaying: Bool
        var recent: Bool
        var podcasts: Bool
        /// When the cheap inputs show no change, the update may still reflect a change to the recents rows.
        var recheckRecentRows: Bool
        var needsUpdate: Bool { nowPlaying || recent || podcasts }
    }

    /// Decides which tabs a change can affect, from the cheap inputs alone.
    ///
    /// Every queue or item change used to read the whole episode table to build Recently Updated before
    /// the skip gate, and then rebuild all three tabs, though auto-advance, a synced position or a
    /// reorder changes only Now Playing. Recently Updated depends on the library, and on which episodes
    /// have been played or queued: an episode that newly enters the player or Up Next is marked
    /// interacted and leaves it, while one leaving the queue (auto-advance, a removal) was already
    /// interacted and changes nothing there.
    ///
    /// - Parameter previous: what the last build used, or `nil` when there is none to compare with
    ///   (first build on this connection, or the persisted tabs are gone): everything is built.
    /// - Parameter recentsForced: a tap asked for Recently Updated to be rebuilt regardless.
    static func refreshPlan(previous: CarPlayContentInputs?, current: CarPlayContentInputs,
                            recentsForced: Bool) -> CarPlayRefreshPlan {
        guard let previous else {
            return CarPlayRefreshPlan(nowPlaying: true, recent: true, podcasts: true, recheckRecentRows: false)
        }
        let libraryChanged = previous.subscriptionCount != current.subscriptionCount
            || previous.libraryIdentity?.profileID != current.libraryIdentity?.profileID
            || previous.libraryIdentity?.feedURLs != current.libraryIdentity?.feedURLs
        let groupsChanged = previous.libraryIdentity?.groupRevision != current.libraryIdentity?.groupRevision
        let preferencesChanged = previous.recentPreferences != current.recentPreferences
        let playerChanged = previous.queueCount != current.queueCount
            || previous.currentId != current.currentId
            || previous.queueSignature != current.queueSignature
        let episodeEnteredPlayer = !current.playerIDs.isSubset(of: previous.playerIDs)
        let recent = recentsForced || libraryChanged || episodeEnteredPlayer || preferencesChanged
        // The Podcasts tab shows each feed's episode count. A feed refresh that auto-queues what it
        // found is how the count moves while driving, and that is an episode entering Up Next.
        let podcasts = libraryChanged || episodeEnteredPlayer || groupsChanged
        // The playing indicator, the offline row and the buffering detail live only in Now Playing.
        let nowPlaying = playerChanged || previous.surface != current.surface
        return CarPlayRefreshPlan(nowPlaying: nowPlaying, recent: recent, podcasts: podcasts,
                                  recheckRecentRows: !nowPlaying && !recent && !podcasts)
    }

    /// A hash over the ordered episode ids AND their playback positions — used
    /// alongside (never instead of) the count/id checks in `updateContent()`'s
    /// skip-refresh gate below. Counts and the current-episode id are blind to
    /// two real changes: a queue *reorder* (same ids, same count, different
    /// order) and a synced *position* update (same ids, same order, different
    /// `positionSeconds`) — both left CarPlay showing a stale Up Next list and
    /// stale "time remaining" text. `Hasher.combine` is order-
    /// sensitive, so folding id + position in queue order captures a reorder for
    /// free; hashing `positionSeconds` alongside each id captures position
    /// drift.
    ///
    /// This value is NEVER persisted and never compared across process
    /// launches — `Hasher`'s seed is randomized per process (the documented
    /// `Hashable` contract), so equality only holds within a single run. That is
    /// exactly how it is used here: compared against `lastQueueSignature`, an
    /// in-memory cache reset on every CarPlay connect.
    static func queueSignature(_ queue: [QueueItem]) -> Int {
        var hasher = Hasher()
        for item in queue {
            hasher.combine(item.id)
            hasher.combine(item.positionSeconds)
            // The title a row shows: a clip row's is its clip's, which neither its id nor its position carries.
            hasher.combine(item.queueClip?.id)
            hasher.combine(item.upNextTitle)
        }
        return hasher.finalize()
    }

    /// What CarPlay shows for an Up Next clip row: the clip's own title, and its range before the show. Nil for an
    /// episode row, which keeps the episode's title and its time remaining.
    static func clipRowText(_ item: QueueItem) -> (text: String, detail: String)? {
        guard let clip = item.queueClip else { return nil }
        return (item.upNextTitle, "\(QueueClipText.range(clip)) \u{00B7} \(item.podcastTitle)")
    }

    /// Resolves which item actually plays for an Up Next row tap. `id` is the
    /// identity captured when the row was built; `queue` must be the LIVE queue
    /// read at tap time, not the queue as it stood when the row was built — rows
    /// sit on screen between `updateContent()` calls, and a sync landing in that
    /// window can move `positionSeconds` (or reorder the queue) without CarPlay
    /// ever refreshing that specific row. Resolving by id against the live queue
    /// is what makes a stale tap reflect the newer state instead of silently
    /// reverting it. `fallback` applies only when the tapped item has
    /// since left the queue entirely (played elsewhere, removed) — there is
    /// nothing live to resolve to, so the fallback plays rather than the tap
    /// silently doing nothing.
    static func resolveQueueItemForTap(id: String, in queue: [QueueItem], fallback: QueueItem) -> QueueItem {
        queue.first { $0.id == id && $0.podcastUrl == fallback.podcastUrl } ?? fallback
    }

    /// Whether the podcast line should be tappable.
    ///
    /// The affordance must never appear when the tap would do nothing: an
    /// unsubscribed show has no `Podcast` to push an episode list for.
    static func shouldEnableAlbumArtistButton(podcastUrl: String?, subscribedUrls: Set<String>) -> Bool {
        guard let podcastUrl else { return false }
        return subscribedUrls.contains(podcastUrl)
    }

    static func recentRowsChanged(previous: [PersistentIdentifier]?, current: [PersistentIdentifier]) -> Bool {
        previous != current
    }

    private func updateContent() {
        // `!= nil` rather than `let`: this is purely a readiness gate — every
        // template call below re-derives its own binding from the property — and
        // the unused shadow was the warning. The three conditions and the early
        // return are unchanged.
        guard interfaceController != nil,
              let podcastManager,
              let playerManager else { return }

        guard playerManager.audioManager.queueRestorationState == .ready else { return }
        let subscriptions = podcastManager.subscriptions
        let queue = playerManager.audioManager.queue
        let currentId = playerManager.currentEpisodeGuid
        let current = CarPlayContentInputs(
            subscriptionCount: subscriptions.count,
            queueCount: queue.count,
            currentId: currentId,
            queueSignature: Self.queueSignature(queue),
            playerIDs: Set(queue.map(\.id)).union(currentId.map { [$0] } ?? []),
            surface: currentSurface(),
            recentPreferences: lastObservedSurface?.recentPreferences ?? settingsManager?.recentEpisodePreferences ?? .init(),
            libraryIdentity: lastObservedSurface?.libraryIdentity ?? currentLibraryIdentity(subscriptions: subscriptions))

        // What changed decides which tabs to touch; queueSignature (order + position) is compared
        // alongside the counts/id, not instead of them — see its doc comment above for why the
        // counts/id alone missed a reorder or a synced position update.
        let haveTabs = nowPlayingTemplate != nil && recentTemplate != nil && podcastsTemplate != nil
            && lastTabDescriptors.count == 3
        let previous: CarPlayContentInputs? = (haveTabs ? lastQueueSignature : nil).map {
            CarPlayContentInputs(subscriptionCount: lastPodcastCount, queueCount: lastQueueCount,
                                 currentId: lastMediaItemId, queueSignature: $0, playerIDs: lastPlayerIDs,
                                 surface: lastSurface, recentPreferences: lastRecentPreferences,
                                 libraryIdentity: lastLibraryIdentity)
        }
        var plan = Self.refreshPlan(previous: previous, current: current, recentsForced: lastRecentRowIDs == nil)

        // Reading Recently Updated walks the episode table, so it happens only when something that
        // feeds it moved, or here, when nothing else did and a hide may be the reason for this call.
        var recentEps: [Episode]?
        if !plan.recent, plan.recheckRecentRows || needsRecentRowCheck {
            let episodes = recentEpisodes(from: podcastManager, preferences: current.recentPreferences)
            recentEps = episodes
            plan.recent = Self.recentRowsChanged(previous: lastRecentRowIDs, current: episodes.map(\.persistentModelID))
        }
        needsRecentRowCheck = false

        // Skip if no structural changes.
        guard plan.needsUpdate else {
            logger.debug("Skipping update — no structural changes")
            return
        }

        lastPodcastCount = current.subscriptionCount
        lastQueueCount = current.queueCount
        lastMediaItemId = currentId
        lastQueueSignature = current.queueSignature
        lastPlayerIDs = current.playerIDs
        lastSurface = current.surface
        lastLibraryIdentity = current.libraryIdentity
        lastRecentPreferences = current.recentPreferences

        // Build fresh content for each tab that needs it. These are throwaway `CPListTemplate`
        // instances used only to compute up-to-date `.sections` and a structure
        // descriptor — what's actually on screen is the persisted template
        // (below), so an in-place update never disturbs anything the user has
        // pushed on top of the tab bar.
        let freshNowPlaying = plan.nowPlaying ? buildNowPlayingTab(surface: current.surface) : nil
        var freshRecent: CPListTemplate?
        if plan.recent {
            let episodes = recentEps ?? recentEpisodes(from: podcastManager, preferences: current.recentPreferences)
            lastRecentRowIDs = episodes.map(\.persistentModelID)
            freshRecent = buildRecentlyUpdatedTab(episodes: episodes)
        }
        let freshPodcasts = plan.podcasts ? buildPodcastsTab(subscriptions: subscriptions) : nil

        // A tab left alone keeps its last descriptor; `haveTabs` guarantees one exists.
        let newDescriptors = [
            freshNowPlaying.map { Self.descriptor(id: "nowPlaying", for: $0) } ?? lastTabDescriptors[0],
            freshRecent.map { Self.descriptor(id: "recent", for: $0) } ?? lastTabDescriptors[1],
            freshPodcasts.map { Self.descriptor(id: "podcasts", for: $0) } ?? lastTabDescriptors[2]
        ]

        if let nowPlayingTemplate, let recentTemplate, let podcastsTemplate,
           !Self.shouldRebuildRoot(old: lastTabDescriptors, new: newDescriptors) {
            // Tab structure unchanged — by far the common case (auto-advance, a
            // feed refresh, a queue reorder). Update the rebuilt tabs' rows in place;
            // `updateSections` never touches interfaceController's
            // pushed-template stack, so a driver mid-Now-Playing or
            // mid-episode-list is never yanked back to the tab bar.
            if let freshNowPlaying { nowPlayingTemplate.updateSections(freshNowPlaying.sections) }
            if let freshRecent { recentTemplate.updateSections(freshRecent.sections) }
            if let freshPodcasts { podcastsTemplate.updateSections(freshPodcasts.sections) }
        } else {
            // First build on this connection, or a genuine structural change —
            // (re)build the root. This is the only path that calls
            // `setRootTemplate`, and it needs all three tabs: `previous` is nil there, so the
            // plan built them all, except after a structural change, where the rest is built now.
            let rootNowPlaying = freshNowPlaying ?? buildNowPlayingTab(surface: current.surface)
            let rootRecent: CPListTemplate
            if let freshRecent {
                rootRecent = freshRecent
            } else {
                let episodes = recentEps ?? recentEpisodes(from: podcastManager, preferences: current.recentPreferences)
                lastRecentRowIDs = episodes.map(\.persistentModelID)
                rootRecent = buildRecentlyUpdatedTab(episodes: episodes)
            }
            let rootPodcasts = freshPodcasts ?? buildPodcastsTab(subscriptions: subscriptions)
            self.nowPlayingTemplate = rootNowPlaying
            self.recentTemplate = rootRecent
            self.podcastsTemplate = rootPodcasts
            let tabBar = CPTabBarTemplate(templates: [rootNowPlaying, rootRecent, rootPodcasts])
            self.tabBarTemplate = tabBar
            self.setRoot(tabBar, animated: true)
            lastTabDescriptors = [
                Self.descriptor(id: "nowPlaying", for: rootNowPlaying),
                Self.descriptor(id: "recent", for: rootRecent),
                Self.descriptor(id: "podcasts", for: rootPodcasts)
            ]
            return
        }

        lastTabDescriptors = newDescriptors
    }
    
    // MARK: - Recently Updated Episodes (shared logic)
    
    /// Shared Recently Updated selection over one windowed fetch (audit 08.8).
    private func recentEpisodes(
        from podcastManager: PodcastManager, preferences: RecentlyUpdatedFilter.Preferences
    ) -> [Episode] {
        RecentlyUpdatedFilter.filter(
            episodes: podcastManager.recentlyUpdatedCandidates(),
            preferences: preferences,
            surface: .carPlay,
            isHidden: { [weak podcastManager] episode in
                podcastManager?.episodeActionSync.isHidden(guid: episode.guid) ?? false
            }
        ).episodes
    }
    
    // MARK: - Now Playing Tab
    
    private func buildNowPlayingTab(surface: CarPlaySurface) -> CPListTemplate {
        var sections: [CPListSection] = []
        
        // Offline indicator
        if let networkMonitor, !networkMonitor.isConnected {
            let offlineItem = CPListItem(
                text: CarPlayCopy.offlineTitle,
                detailText: CarPlayCopy.offlineDetail
            )
            offlineItem.setImage(UIImage(systemName: "wifi.slash") ?? UIImage())
            sections.append(CPListSection(items: [offlineItem], header: nil, sectionIndexTitle: nil))
        }
        
        // Current item
        if let current = audioManager?.currentItem {
            let detailText = surface.status.subtitle(show: current.podcastTitle)
            let item = CPListItem(text: current.title, detailText: detailText)
            item.isPlaying = audioManager?.isPlaying ?? false
            item.handler = { [weak self] _, completion in
                guard let self else { completion(); return }
                
                // Push the Now Playing template IMMEDIATELY — the user tapped
                // "play" and expects to see the Now Playing screen right away.
                // play() now sets MPNowPlayingInfoCenter metadata synchronously
                // (Fix 1 in AudioManager), so the template will have title/artwork
                // available when it appears. Audio starts in the background.
                self.pushNowPlaying(context: "now-playing row tap")
                
                // Start playback after showing the template. play() handles both
                // hot resume (AVPlayer has item) and cold-start bootstrap.
                if !(self.audioManager?.isPlaying ?? false) {
                    self.audioManager?.play()
                }
                completion()
            }
            loadArtwork(url: current.artworkUrl, into: item)
            sections.append(CPListSection(items: [item], header: CarPlayCopy.nowPlayingTitle, sectionIndexTitle: nil))
        }
        
        // Up Next queue — already upcoming-only, no filter needed
        let upNext = audioManager?.queue ?? []
        
        if !upNext.isEmpty {
            let items = upNext.prefix(20).map { queueItem -> CPListItem in
                var text = queueItem.title
                var detail = queueItem.podcastTitle
                if let clipText = Self.clipRowText(queueItem) {
                    (text, detail) = clipText
                } else if queueItem.positionSeconds > 0, let dur = queueItem.durationSeconds, dur > 0 {
                    let remaining = max(0, dur - queueItem.positionSeconds)
                    detail += " • \(DurationFormatting.remaining(TimeInterval(remaining)))"
                }
                
                let item = CPListItem(text: text, detailText: detail)
                // Capture only the id for the live-resolution path —
                // `queueItem` itself is still captured, but ONLY as the
                // documented fallback for "item left the queue" inside
                // playQueueItem, never read directly for position. That is what
                // makes the stale-capture bug structurally unrepresentable here
                // rather than merely handled: there is no code path in this
                // closure that can hand a stale position to playback.
                let tappedId = queueItem.id
                item.handler = { [weak self] _, completion in
                    self?.playQueueItem(tappedId: tappedId, fallback: queueItem)
                    completion()
                }
                loadArtwork(url: queueItem.artworkUrl, into: item)
                return item
            }
            sections.append(CPListSection(items: items, header: CarPlayCopy.upNextSection, sectionIndexTitle: nil))
        }
        
        let template = CPListTemplate(title: CarPlayCopy.nowPlayingTitle, sections: sections)
        template.tabSystemItem = .mostRecent
        template.emptyViewTitleVariants = [CarPlayCopy.nowPlayingEmptyTitle]
        template.emptyViewSubtitleVariants = [CarPlayCopy.nowPlayingEmptySubtitle]
        return template
    }
    
    // MARK: - Recently Updated Tab
    
    /// One short-date formatter for every CarPlay row, instead of one per row (audit 08.8).
    private static let shortDateFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateStyle = .short
        return formatter
    }()

    private func buildRecentlyUpdatedTab(episodes: [Episode]) -> CPListTemplate {
        let items = episodes.map { episode -> CPListItem in
            var detail = episode.podcastTitle ?? ""
            if let date = episode.pubDate {
                detail += " • " + Self.shortDateFormatter.string(from: date)
            }
            
            let isPlaying = episode.guid == audioManager?.currentItem?.id && (audioManager?.isPlaying ?? false)
            let item = CPListItem(text: episode.title, detailText: detail)
            item.isPlaying = isPlaying
            // Only the identity is captured: the episode is found again when tapped.
            let guid = episode.guid
            let feedURL = episode.podcast?.url
            item.handler = { [weak self] _, completion in
                guard let self else { completion(); return }
                guard let feedURL, let live = self.podcastManager?.subscribedEpisode(feedURL: feedURL, guid: guid),
                      let show = live.podcast else {
                    self.logger.info("⟦carplay⟧ tap on a row whose show left the library — ignored")
                    completion()
                    return
                }
                self.playEpisode(live, from: show)
                completion()
            }
            loadArtwork(url: episode.imageUrl ?? episode.podcast?.logoUrl, into: item)
            return item
        }
        
        let template = CPListTemplate(
            title: CarPlayCopy.recentTitle,
            sections: [CPListSection(items: items, header: CarPlayCopy.recentSection, sectionIndexTitle: nil)]
        )
        template.tabSystemItem = .recents
        template.emptyViewTitleVariants = [CarPlayCopy.recentEmptyTitle]
        template.emptyViewSubtitleVariants = [CarPlayCopy.recentEmptySubtitle]
        return template
    }
    
    // MARK: - Podcasts Tab
    
    private func buildPodcastsTab(subscriptions: [Podcast]) -> CPListTemplate {
        // Check if groups are configured
        let profileId = settingsManager?.activeProfileId ?? podcastManager?.activeProfileId ?? "global"
        let groups = PodcastGroup.loadGroups(forProfileId: profileId)
        // Every row's count from one call per build, not a store query inside each row (audit 08.8).
        let episodeCounts = podcastManager?.episodeCountsBySubscribedPodcast() ?? [:]
        
        var sections: [CPListSection] = []
        
        if groups.isEmpty {
            // Flat list — no groups configured
            let items = subscriptions.map { podcast -> CPListItem in
                buildPodcastListItem(podcast, episodeCount: episodeCounts[podcast.url] ?? 0)
            }
            sections.append(CPListSection(items: items, header: CarPlayCopy.librarySection(count: items.count), sectionIndexTitle: nil))
        } else {
            // Grouped sections
            // A show under a folder this profile does not hold lands under "Other", not nowhere.
            let (byGroup, ungrouped) = PodcastGroup.grouping(of: subscriptions, groups: groups)
            
            for group in groups.sorted(by: { $0.sortOrder < $1.sortOrder }) {
                let groupPodcasts = byGroup[group.id] ?? []
                guard !groupPodcasts.isEmpty else { continue }
                let items = groupPodcasts.map { buildPodcastListItem($0, episodeCount: episodeCounts[$0.url] ?? 0) }
                sections.append(CPListSection(items: items, header: group.name, sectionIndexTitle: nil))
            }
            
            // Ungrouped podcasts
            if !ungrouped.isEmpty {
                let items = ungrouped.map { buildPodcastListItem($0, episodeCount: episodeCounts[$0.url] ?? 0) }
                sections.append(CPListSection(items: items, header: CarPlayCopy.otherSection, sectionIndexTitle: nil))
            }
        }
        
        let template = CPListTemplate(title: CarPlayCopy.podcastsTitle, sections: sections)
        template.tabSystemItem = .featured
        template.emptyViewTitleVariants = [CarPlayCopy.podcastsEmptyTitle]
        template.emptyViewSubtitleVariants = [CarPlayCopy.podcastsEmptySubtitle]
        return template
    }
    
    /// The live, subscribed show a library row names, found when the row is tapped. A row sits on
    /// screen between rebuilds, and the show may have been unsubscribed or removed by sync since: such a row resolves
    /// to nil and the tap is ignored, rather than reading a deleted model.
    static func podcastForTap(url: String, in subscriptions: [Podcast]) -> Podcast? {
        subscriptions.first { $0.modelContext != nil && !$0.isDeleted && $0.url == url }
    }

    /// Build a CPListItem for a single podcast in the Podcasts tab.
    private func buildPodcastListItem(_ podcast: Podcast, episodeCount: Int) -> CPListItem {
        let item = CPListItem(
            text: podcast.title,
            detailText: CarPlayCopy.episodeCount(episodeCount)
        )
        // Only the feed URL is captured: the show is found again when tapped.
        let feedURL = podcast.url
        item.handler = { [weak self] _, completion in
            guard let self else { completion(); return }
            guard let live = Self.podcastForTap(url: feedURL, in: self.podcastManager?.subscriptions ?? []) else {
                self.logger.info("⟦carplay⟧ tap on a row whose show left the library — ignored")
                completion()
                return
            }
            self.showEpisodes(for: live)
            completion()
        }
        loadArtwork(url: podcast.logoUrl, into: item)
        return item
    }
    
    // MARK: - Episode List (pushed)

    /// How many episodes one podcast's pushed list carries. CarPlay lists are
    /// scrolled at a glance, and the templates are capped by the framework
    /// anyway; this is the app-side bound.
    static let episodeListLimit = 50

    /// The episodes CarPlay shows for one podcast.
    ///
    /// Applies the same two visibility rules the phone does, via the shared
    /// `EpisodeVisibility` definition rather than a second copy of the
    /// predicate — a hand-copied duplicate is how the app once reported
    /// different unplayed counts on different screens.
    ///
    /// `showHidden: false` is not a defaulted convenience: the car has no
    /// *Show Hidden* toggle, so there is no state in which a shelved episode
    /// should appear here. The phone can offer both because it has the switch.
    ///
    /// Filtering happens BEFORE the cap. The other order looks equivalent and
    /// is not: a podcast whose newest `episodeListLimit` episodes are all
    /// played would cap to a set that then filters to nothing, showing an empty
    /// car screen while unplayed episodes sat just past the cut — the exact
    /// library where Hide Played is switched on.
    static func episodeListContents(
        from sorted: [Episode],
        hidePlayed: Bool,
        isHidden: (Episode) -> Bool,
        limit: Int
    ) -> [Episode] {
        let visible = EpisodeVisibility.visible(
            sorted,
            hidePlayed: hidePlayed,
            showHidden: false,
            isHidden: isHidden
        )
        return Array(visible.prefix(limit))
    }

    /// Feed URL of the last podcast whose episode list was shown. A test
    /// seam in the `testableObserverRegistrationCount` mould: `push()` is a
    /// no-op without an interface controller, so nothing else observable
    /// records that a tap resolved to a list.
    var testableLastEpisodeListPodcastUrl: String?

    private func showEpisodes(for podcast: Podcast) {
        testableLastEpisodeListPodcastUrl = podcast.url
        let feedURL = podcast.url
        let sorted = podcast.episodes.sorted(by: episodesByFeedOrder)

        // `hidePlayedEpisodes` defaults to false when no SettingsManager has been
        // injected (tests, or a CarPlay scene that connected before wiring): the
        // safe fallback is to show more, never to silently hide a user's episodes.
        let items = Self.episodeListContents(
            from: sorted,
            hidePlayed: settingsManager?.hidePlayedEpisodes ?? false,
            isHidden: { [weak podcastManager] episode in
                podcastManager?.episodeActionSync.isHidden(guid: episode.guid) ?? false
            },
            limit: Self.episodeListLimit
        ).map { episode -> CPListItem in
            var detail = ""
            if let date = episode.pubDate {
                detail = Self.shortDateFormatter.string(from: date)
            }
            
            let isPlaying = episode.guid == audioManager?.currentItem?.id && (audioManager?.isPlaying ?? false)
            let item = CPListItem(text: episode.title, detailText: detail)
            item.isPlaying = isPlaying
            // Only the identity is captured: the episode is found again when tapped.
            let guid = episode.guid
            item.handler = { [weak self] _, completion in
                guard let self else { completion(); return }
                guard let live = self.podcastManager?.subscribedEpisode(feedURL: feedURL, guid: guid),
                      let show = live.podcast else {
                    self.logger.info("⟦carplay⟧ tap on a row whose show left the library — ignored")
                    completion()
                    return
                }
                self.playEpisode(live, from: show)
                completion()
            }
            loadArtwork(url: episode.imageUrl ?? podcast.logoUrl, into: item)
            return item
        }
        
        let template = CPListTemplate(
            title: podcast.title,
            sections: [CPListSection(items: items)]
        )
        
        push(template, context: "podcast episode list")
    }

    // MARK: - Template Stack

    /// Whether the Now Playing template may be pushed onto `stack`.
    ///
    /// `CPNowPlayingTemplate.shared` is a singleton, so "push it again" means
    /// pushing the very object already in the navigation hierarchy.
    /// `CPInterfaceController` rejects that, and with no completion handler
    /// attached the rejection arrives as an uncaught `NSException` — a SIGABRT,
    /// not a logged error. Identity is the test, not equality, and the whole
    /// stack matters rather than just its top: a Now Playing buried under a
    /// podcast list the user drilled into afterwards is still present.
    static func shouldPushNowPlaying(onto stack: [CPTemplate]) -> Bool {
        !stack.contains { $0 === CPNowPlayingTemplate.shared }
    }

    /// Push `template`, reporting any failure instead of raising.
    ///
    /// The completion handler is not optional in practice. `CPInterfaceController`
    /// raises an uncaught `NSException` out of `_handleCompletion:withSuccess:error:`
    /// when an operation fails and the caller passed `nil` — there is nowhere else
    /// for the `NSError` to go. Supplying a handler turns a `SIGABRT` into a log
    /// line, which is the house rule: log and continue, never crash.
    private func push(_ template: CPTemplate, animated: Bool = true, context: String) {
        guard let interfaceController else {
            logger.debug("Skipped \(context) push — no interface controller")
            return
        }
        let log = logger
        // The CPInterfaceController completion blocks are untyped (not main-actor, not Sendable): `@Sendable`
        // keeps them free of an inherited executor check. They capture only `log` and `context`.
        interfaceController.pushTemplate(template, animated: animated, completion: { @Sendable success, error in
            guard !success else { return }
            log.error("CarPlay push failed (\(context, privacy: .public)): \(error?.localizedDescription ?? "unknown error")")
        })
    }

    /// Push Now Playing unless it is already in the navigation hierarchy.
    ///
    /// Two taps inside the 0.3s window the tap handlers schedule against would
    /// otherwise queue two pushes of the same singleton, and the second is the
    /// illegal one. `suppressUpdates` guards the content refresh, not this.
    private func pushNowPlaying(context: String) {
        guard let interfaceController else {
            logger.debug("Skipped Now Playing push (\(context)) — no interface controller")
            return
        }
        guard Self.shouldPushNowPlaying(onto: interfaceController.templates) else {
            logger.debug("Skipped duplicate Now Playing push (\(context)) — already in the template stack")
            return
        }
        push(CPNowPlayingTemplate.shared, context: context)
    }

    /// Set the root template, reporting any failure instead of raising.
    private func setRoot(_ template: CPTemplate, animated: Bool = true) {
        guard let interfaceController else { return }
        let log = logger
        interfaceController.setRootTemplate(template, animated: animated, completion: { @Sendable success, error in
            guard !success else { return }
            log.error("CarPlay setRootTemplate failed: \(error?.localizedDescription ?? "unknown error")")
        })
    }

    /// Present `template`, reporting any failure instead of raising.
    ///
    /// Same contract as `push`: `CPInterfaceController` raises an uncaught
    /// `NSException` when an operation fails and the caller passed `nil`, because
    /// there is nowhere else for the `NSError` to go. Only one template may be
    /// presented at a time, so a presentation while one is already up is guarded
    /// rather than attempted.
    private func present(_ template: CPTemplate, animated: Bool = true, context: String) {
        guard let interfaceController else {
            logger.debug("Skipped \(context) present — no interface controller")
            return
        }
        guard interfaceController.presentedTemplate == nil else {
            logger.debug("Skipped \(context) present — a template is already presented")
            return
        }
        let log = logger
        interfaceController.presentTemplate(template, animated: animated, completion: { @Sendable success, error in
            guard !success else { return }
            log.error("CarPlay present failed (\(context, privacy: .public)): \(error?.localizedDescription ?? "unknown error")")
        })
    }

    // MARK: - Playback Actions

    /// The position a CarPlay tap hands to `PlayerManager.playEpisode(_:position:)`.
    ///
    /// A PLAYED episode replays from the start. Mark-played sets
    /// `listenedSeconds = durationSeconds`, so "resume where the user left off" aimed a
    /// finished episode at its own end: playing it un-plays the row and POSTs
    /// `uncompletePlayback`, then the seek to that captured end position immediately
    /// re-completed it — one tap, an un-complete and a completion, for a state that
    /// lasted about a second. Returning nil hands the decision to the shared rule every
    /// other surface already uses (`QueueItem.from`, which stores
    /// `episode.isPlayed ? 0 : episode.listenedSeconds`), so CarPlay and the in-app
    /// Play button now replay a finished episode identically.
    ///
    /// **The `isPlayed` check is the load-bearing part, not where this runs.** An earlier
    /// version of this comment claimed the call site had to read the position ABOVE
    /// `playEpisode` because the un-play inside it zeroes `listenedSeconds`, and that
    /// reading below would break ordinary resume. That is false, and it should not be
    /// repeated: `PlayerManager.playEpisode` captures `wasPlayed` before any mutation
    /// (PlayerManager.swift:559) and gates the un-play on it (:591), so an episode that
    /// was never finished is never touched. Reading afterwards would in fact return nil
    /// for a played episode either way — via `listenedSeconds == 0` where the un-play
    /// ran, and via `isPlayed` still being true in the branch where it is skipped for an
    /// empty feed URL (:594-596). Both orderings agree, *because* this keys on the flag
    /// rather than on where `listenedSeconds` happens to sit.
    ///
    /// The call site reads above the call anyway, for two reasons that are not that one:
    /// the position is an argument to that call, so it must be evaluated first; and
    /// keeping the answer a function of the episode row as the tap found it leaves the
    /// decision entirely to this function, instead of splitting it across another
    /// function's side effect. Anyone tempted to drop the `isPlayed` check because
    /// "`listenedSeconds` is zero by then" should note the empty-feed-URL branch above,
    /// where it is not.
    static func resumePosition(for episode: Episode) -> TimeInterval? {
        guard !episode.isPlayed, episode.listenedSeconds > 0 else { return nil }
        return TimeInterval(episode.listenedSeconds)
    }

    private func playEpisode(_ episode: Episode, from podcast: Podcast) {
        suppressUpdates = true
        debounceTimer?.invalidate()
        
        // Resume from where the user left off — unless the episode is already
        // finished, in which case it replays from the start (see resumePosition,
        // which keys on isPlayed; this being above the call is not what makes it
        // correct, it is just where an argument has to be evaluated).
        let position: TimeInterval? = Self.resumePosition(for: episode)
        playerManager?.playEpisode(episode, position: position)
        
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { [weak self] in
            self?.pushNowPlaying(context: "episode tap")
        }
        
        DispatchQueue.main.asyncAfter(deadline: .now() + 2.0) { [weak self] in
            self?.suppressUpdates = false
            // The player's own fields are left as the last build saw them: the play changed them
            // (and the episode is new to the player), so the next update rebuilds Now Playing too.
            // Seeding them to the current state would make `refreshPlan` see no player change, and
            // Now Playing would keep showing the previous episode.
            self?.lastPodcastCount = self?.podcastManager?.subscriptions.count ?? 0
            self?.lastRecentRowIDs = nil  // Force recent tab refresh after playing an episode
            // The update has to be asked for: `suppressUpdates` swallowed every event raised during the tap, and
            // nothing else triggers a refresh once it lifts (an Up Next tap does the same).
            self?.scheduleUpdate()
        }
    }
    
    /// - Parameters:
    ///   - tappedId: the episode id captured when the Up Next row was built.
    ///   - fallback: the QueueItem captured at build time, used ONLY if
    ///     `tappedId` is no longer in the live queue (see
    ///     `resolveQueueItemForTap`'s doc comment). Never read for position
    ///     when the live item is present.
    private func playQueueItem(tappedId: String, fallback: QueueItem) {
        suppressUpdates = true
        debounceTimer?.invalidate()

        // Resolve against the LIVE queue at tap time — a sync that
        // landed while this row sat on screen may have moved positionSeconds or
        // reordered the queue without CarPlay refreshing this specific row.
        let live = Self.resolveQueueItemForTap(id: tappedId, in: audioManager?.queue ?? [], fallback: fallback)

        if live.isClipRow {
            Task {
                await audioManager?.playEpisode(live, initialPosition: TimeInterval(live.positionSeconds), preserveCurrent: true)
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { [weak self] in
                self?.pushNowPlaying(context: "queue item tap")
            }
        } else if let playback = playerManager?.playExplicitQueueItem(live, preserveCurrent: true) {
            Task { [weak self] in
                if await playback.value { self?.pushNowPlaying(context: "queue item tap") }
            }
        }

        DispatchQueue.main.asyncAfter(deadline: .now() + 2.0) { [weak self] in
            self?.suppressUpdates = false
            // The player fields the last build saw are left alone, as `playEpisode(_:from:)` leaves them: the
            // tap changed the current episode and the queue, so the plan sees a player change and rebuilds
            // Now Playing. Seeding them with the live state made it see none, and the list kept the previous
            // episode. The update has to be asked for, because `suppressUpdates` swallowed every event
            // raised during the tap.
            self?.scheduleUpdate()
        }
    }
    
    // MARK: - Now Playing Buttons

    /// Builds and sets the Now Playing button array: three controls the user
    /// chose, then the system "more" button holding everything else.
    ///
    /// Four, not five. `CPNowPlayingTemplate` accepts at most 5 and spreads
    /// whatever it is given across the row, so the count is the spacing — Apple
    /// Music supplies 4, Apple Podcasts 3, and we supplied 5.
    ///
    /// Internal (not `private`) so it's directly unit testable — same
    /// rationale as `downsampledThumbnail` below: exercising it directly
    /// against `CPNowPlayingTemplate.shared.nowPlayingButtons` is the only
    /// way to pin that a REFRESH actually replaces the row's baked-in
    /// `isEnabled` snapshot, as opposed to `button(for:)` alone, which always
    /// reads live state and would pass whether or not the refresh trigger
    /// exists.
    func updateCarPlayButtons() {
        let layout = settingsManager?.carPlayControlsLayout ?? LayoutCatalog.carPlayControls
        let resolved = CarPlayControlRow.resolve(layout)

        var buttons: [CPNowPlayingButton] = resolved.visible.map { button(for: $0) }
        // CPNowPlaying*Button handlers are plain blocks with no documented thread. `@Sendable` drops the
        // inherited executor check; performOnMainActor runs the body synchronously when already on main.
        buttons.append(CPNowPlayingMoreButton { @Sendable [weak self] _ in
            performOnMainActor { [weak self] in self?.pushMoreList(for: resolved.overflow) }
        })

        CPNowPlayingTemplate.shared.updateNowPlayingButtons(buttons)

        // The podcast title is tappable only when it resolves to a subscribed
        // Podcast. This method is called both on every current-item
        // change (wired to AudioManager.onItemChanged by
        // testableWireItemChangedHandler() — the affordance depends on ITEM
        // identity, and that hook fires unconditionally on every switch,
        // unlike a chapter-index transition) and on every chapter-boundary
        // event (wired to ChapterCoordinator.onChapterChanged by
        // testableWireChapterChangedHandler(), for the chapter buttons'
        // own isEnabled just below) — so the affordance never lags the row
        // it belongs to, and is simply recomputed redundantly, harmlessly,
        // on the chapter-only trigger.
        let subscribedUrls = Set((podcastManager?.subscriptions ?? []).map { $0.url })
        CPNowPlayingTemplate.shared.isAlbumArtistButtonEnabled = Self.shouldEnableAlbumArtistButton(
            podcastUrl: audioManager?.currentItem?.podcastUrl,
            subscribedUrls: subscribedUrls)
    }

    /// Whether a control can actually do something right now. One decision
    /// function, so the row's `isEnabled` and the more sheet's
    /// contents (`actionableControls(in:)`, below) can never disagree about
    /// what is actionable.
    func isActionable(_ control: CarPlayControlType) -> Bool {
        switch control {
        case .nextChapter, .previousChapter:
            return !(chapterCoordinator?.visibleChapters ?? []).isEmpty
        case .markPlayed, .favorite:
            // Both handlers already bail out on a nil current item (with only
            // a .debug log) — reachable after stop(), or before anything has
            // ever loaded, while Now Playing is still in the CarPlay template
            // stack. An enabled control that silently does nothing is exactly
            // what isEnabled exists to prevent.
            return audioManager?.currentItem != nil
        default:
            return true
        }
    }

    /// One control's button, with its live enabled/selected state applied.
    ///
    /// Internal (not `private`) so it's directly unit testable — see
    /// `updateCarPlayButtons()`'s doc comment above.
    func button(for control: CarPlayControlType) -> CPNowPlayingButton {
        switch control {
        case .playbackRate:
            let rate = audioManager?.playbackRate ?? 1.0
            return CPNowPlayingImageButton(
                image: labeledImage(systemName: control.icon, label: CarPlayCopy.playbackRate(rate))
            ) { @Sendable [weak self] _ in performOnMainActor { [weak self] in self?.cyclePlaybackRate() } }

        case .nextChapter, .previousChapter:
            let isNext = control == .nextChapter
            let button = CPNowPlayingImageButton(
                image: labeledImage(systemName: control.icon,
                                    label: isNext ? CarPlayCopy.nextChapter : CarPlayCopy.previousChapter)
            ) { @Sendable [weak self] _ in
                performOnMainActor { [weak self] in
                    if isNext { self?.seekToNextChapter() } else { self?.seekToPreviousChapter() }
                }
            }
            // Disabled beats a silent no-op: today these buttons look live on an
            // episode with no chapters and do nothing but log at .debug.
            // Routed through isActionable(_:) so the more sheet's
            // contents can never disagree with this.
            button.isEnabled = isActionable(control)
            return button

        case .trimSilence:
            let on = audioManager?.skipSilenceEnabled ?? false
            let button = CPNowPlayingImageButton(
                image: labeledImage(systemName: on ? "waveform.path.badge.minus" : control.icon,
                                    label: on ? CarPlayCopy.silenceOn : CarPlayCopy.silenceOff)
            ) { @Sendable [weak self] _ in performOnMainActor { [weak self] in self?.toggleTrimSilence() } }
            button.isSelected = on
            return button

        case .volumeBoost:
            let on = audioManager?.volumeBoostEnabled ?? false
            let button = CPNowPlayingImageButton(
                image: labeledImage(systemName: control.icon, label: CarPlayCopy.volumeBoost)
            ) { @Sendable [weak self] _ in performOnMainActor { [weak self] in self?.toggleVolumeBoost() } }
            button.isSelected = on
            return button

        case .markPlayed:
            let button = CPNowPlayingImageButton(
                image: labeledImage(systemName: control.icon, label: CarPlayCopy.markPlayed)
            ) { @Sendable [weak self] _ in
                performOnMainActor { [weak self] in self?.markCurrentEpisodePlayedFromCarPlay() }
            }
            // Disabled beats a silent no-op: the handler already bails out on
            // a nil current item. Routed through isActionable(_:)
            // so the more sheet's contents can never disagree with this.
            button.isEnabled = isActionable(control)
            return button

        case .favorite:
            let button = CPNowPlayingImageButton(
                image: labeledImage(systemName: control.icon, label: CarPlayCopy.favorite)
            ) { @Sendable [weak self] _ in performOnMainActor { [weak self] in self?.toggleCurrentEpisodeFavorite() } }
            button.isEnabled = isActionable(control)
            return button

        case .sleepTimer:
            return CPNowPlayingImageButton(
                image: labeledImage(systemName: control.icon, label: CarPlayCopy.sleepTimer)
            ) { @Sendable [weak self] _ in performOnMainActor { [weak self] in self?.pushSleepTimerList() } }
        }
    }

    /// One tap advances the rate one rung and wraps, replacing the −/+ pair.
    private func cyclePlaybackRate() {
        guard let audio = audioManager else { return }
        let next = CarPlayControlRow.nextRate(after: audio.playbackRate)
        audio.setPlaybackRate(next)
        logger.info("CarPlay rate cycled to \(next)×")
        updateCarPlayButtons()
    }

    /// Volume boost fires NO change callback, unlike trim silence — so refresh
    /// the row here rather than waiting for a notification that never comes.
    private func toggleVolumeBoost() {
        guard let audio = audioManager else { return }
        audio.volumeBoostEnabled.toggle()
        logger.info("CarPlay volume boost: \(audio.volumeBoostEnabled ? "ON" : "OFF")")
        updateCarPlayButtons()
    }

    // MARK: - More Sheet & Sleep Timer

    /// The controls `pushMoreList(for:)` actually turns into rows, after
    /// `isActionable(_:)` removes anything that cannot act right now
    /// — e.g. mark-played/favorite with nothing playing, or a
    /// chapter control on an episode with no chapters. A `CPListItem` carries
    /// no enabled/disabled concept, unlike `CPNowPlayingButton`, so an
    /// unactionable control must be absent from the list rather than present
    /// and silently dead.
    ///
    /// Internal (not `private`), same rationale as `button(for:)` above: a
    /// unit test has no `CPInterfaceController` to inspect what `present(_:)`
    /// constructs, so this is the seam that lets a test pin the sheet's
    /// CONTENTS without reaching into CarPlay's UI construction.
    func actionableControls(in controls: [CarPlayControlType]) -> [CarPlayControlType] {
        controls.filter(isActionable)
    }

    /// Pushes everything not drawn in the row as its own screen.
    ///
    /// A **pushed `CPListTemplate`**, not a `CPActionSheetTemplate`, and the
    /// difference is two measured bugs rather than a matter of taste.
    ///
    /// An action sheet silently keeps only its **first three** actions. That is
    /// undocumented — the header states no limit, and unlike `CPAlertTemplate`
    /// there is no `maximumActionCount` to ask — so it had to be measured:
    /// 4, 5 and 6 actions in, 3 out every time. With five overflow controls,
    /// two were simply unreachable in the car, while the settings screen's own
    /// footer (`carplay.layout.overflowFooter`) promised "These are still
    /// available — tap More to reach them."
    ///
    /// An action sheet also has no dismiss of its own. Apple's header: it
    /// "must be dismissed with a button press before the user may return to
    /// using the app". Since every action did something, the only ways out were
    /// destructive — mark played, toggle a setting, start a timer. Reported
    /// from a real car.
    ///
    /// A pushed list retires both. It gets CarPlay's own back button, and its
    /// limits are queryable and vast rather than hidden: `maximumItemCount` is
    /// 500 and `maximumSectionCount` 200 on iOS 27, measured keeping 4, 8 and
    /// 12 items of 12 against the sheet's 3.
    ///
    /// Filtered through `actionableControls(in:)` first — the
    /// emptiness guard below runs on that FILTERED list, so filtering out
    /// everything in a small overflow does not push an empty screen.
    private func pushMoreList(for controls: [CarPlayControlType]) {
        guard let template = moreListTemplate(for: controls) else { return }
        push(template, context: "more list")
    }

    /// The more list as a built template, not yet pushed.
    ///
    /// Internal for the same reason as `actionableControls(in:)` above: a unit
    /// test has no `CPInterfaceController`, so it cannot observe what `push(_:)`
    /// puts on screen. It *can* read a template — `sections` and `itemCount`
    /// are readable — so building it behind this seam is what lets a test pin
    /// what the driver is actually offered, and pin that nothing is dropped.
    ///
    /// Nil when nothing is actionable, which is the caller's
    /// emptiness guard living here rather than being copied into it.
    func moreListTemplate(for controls: [CarPlayControlType]) -> CPListTemplate? {
        let actionable = actionableControls(in: controls)
        guard !actionable.isEmpty else { return nil }
        let items = actionable.map { control -> CPListItem in
            let item = CPListItem(text: String(localized: control.title), detailText: nil)
            item.setImage(UIImage(systemName: control.icon) ?? UIImage())
            // completion() on EVERY path, including the dead-self one: a list
            // item handler that never completes leaves CarPlay's row spinner
            // running forever.
            item.handler = { [weak self] _, completion in
                self?.performControlAction(control)
                completion()
            }
            return item
        }
        return CPListTemplate(
            title: CarPlayCopy.moreTitle,
            sections: [CPListSection(items: items, header: nil, sectionIndexTitle: nil)])
    }

    /// One control's action, shared between a row button and a more-sheet row.
    /// `CPNowPlayingButton` exposes no readable handler once built, so this is
    /// the seam that lets a more-sheet row invoke the same behaviour
    /// `button(for:)` wires up rather than duplicating the wiring there.
    private func performControlAction(_ control: CarPlayControlType) {
        switch control {
        case .playbackRate:    cyclePlaybackRate()
        case .nextChapter:     seekToNextChapter()
        case .previousChapter: seekToPreviousChapter()
        case .trimSilence:     toggleTrimSilence()
        case .volumeBoost:     toggleVolumeBoost()
        case .markPlayed:      markCurrentEpisodePlayedFromCarPlay()
        case .favorite:        toggleCurrentEpisodeFavorite()
        case .sleepTimer:      pushSleepTimerList()
        }
    }

    /// Pushes the app's own sleep-timer presets as their own screen.
    ///
    /// Same reason as `pushMoreList(for:)`, and the cost here was concrete: as
    /// an action sheet this kept only the first three of four presets, so
    /// **60 minutes was never selectable from CarPlay** — silently, with
    /// `SleepTimerManager.presets` and its test both still saying four.
    ///
    /// The minute labels come from `DateComponentsFormatter`, not `CarPlayCopy`:
    /// the OS localizes them for free, so no new catalog key is needed for a
    /// plain "N minutes" phrase. The screen's title reuses the control's own
    /// already-localized name ("Sleep Timer") rather than the 54 pt button
    /// label ("Sleep"), which is abbreviated for a pixel budget a pushed screen
    /// does not have.
    private func pushSleepTimerList() {
        push(sleepTimerListTemplate(), context: "sleep timer list")
    }

    /// The sleep-timer list as a built template, not yet pushed — the same test
    /// seam as `moreListTemplate(for:)`, and for the same reason.
    func sleepTimerListTemplate() -> CPListTemplate {
        let formatter = DateComponentsFormatter()
        formatter.allowedUnits = [.minute]
        formatter.unitsStyle = .full
        let items = SleepTimerManager.presets.map { minutes -> CPListItem in
            let label = formatter.string(from: TimeInterval(minutes * 60)) ?? "\(minutes)"
            let item = CPListItem(text: label, detailText: nil)
            item.handler = { [weak self] _, completion in
                self?.sleepTimerManager?.start(minutes: minutes)
                completion()
            }
            return item
        }
        return CPListTemplate(
            title: String(localized: CarPlayControlType.sleepTimer.title),
            sections: [CPListSection(items: items, header: nil, sectionIndexTitle: nil)])
    }

    // MARK: - Episode Actions

    /// Marks the currently playing episode finished, routed through
    /// `PlayerManager.markCurrentEpisodeAsPlayed()` — never the data-layer
    /// `PodcastManager.markEpisodeAsPlayed(podcastUrl:episodeGuid:)`.
    ///
    /// The data-layer call flips the row and syncs it but does nothing to the
    /// transport, and the episode this button targets is BY CONSTRUCTION the
    /// one currently loaded (`audioManager?.currentItem`): calling it directly
    /// left the finished episode playing (no advance, no stop), sent a
    /// duplicate `play` `EpisodeAction` once playback ended naturally on its
    /// own, and pinned `listenedSeconds` to `durationSeconds` while a later
    /// progress write landed on an already-"complete" row.
    /// `PlayerManager.markCurrentEpisodeAsPlayed()` also carries the
    /// `isAdvancingQueue` re-entrancy guard and sets `isPlayed` before any
    /// transition, neither of which the data-layer call has — see
    /// `MarkPlayedCurrentEpisodeGateTests` for the invariant this restores.
    ///
    /// Named distinctly from `PlayerManager.markCurrentEpisodeAsPlayed()` on
    /// purpose: this method used to be `markCurrentEpisodePlayed()`, and the
    /// two near-identical names are part of why CarPlay called the wrong one
    /// for ten reviews running.
    private func markCurrentEpisodePlayedFromCarPlay() {
        guard let playerManager else {
            logger.debug("Skipped mark-played — no player manager")
            return
        }
        playerManager.markCurrentEpisodeAsPlayed()
        logger.info("CarPlay marked played via PlayerManager.markCurrentEpisodeAsPlayed()")
    }

    /// Stars or un-stars the currently playing episode.
    ///
    /// `toggleFavorite(queueItem:)` resolves the `Episode` row itself when there is one,
    /// and otherwise stars the queue item directly — so the button also works for a
    /// favorite playing from its fallback row, whose `Episode` is gone.
    /// It used to log "no Episode found" and do nothing there.
    private func toggleCurrentEpisodeFavorite() {
        guard let item = audioManager?.currentItem else {
            logger.debug("Skipped favorite toggle — no current item")
            return
        }
        podcastManager?.toggleFavorite(queueItem: item)
    }

    // MARK: - Trim Silence
    
    private func toggleTrimSilence() {
        guard let audio = audioManager else { return }
        audio.skipSilenceEnabled.toggle()
        logger.info("CarPlay trim silence: \(audio.skipSilenceEnabled ? "ON" : "OFF")")
        updateCarPlayButtons()
    }
    
    // MARK: - Chapter Navigation
    //
    // Reads straight from ChapterCoordinator.visibleChapters rather
    // than hand-rolling a fallback chain — the old chain here called only
    // `ChapterService.shared.fetchChapters(url:)` then description parsing,
    // silently skipping inline Podlove `chaptersJSON`, so a Podlove-only feed
    // showed no chapters at all in CarPlay. The coordinator's own fallback
    // chain (embedded → podcast:chapters JSON → inline Podlove → description)
    // fixes that. See `chapterCoordinator`'s doc comment above for why no
    // `MainActor.run` is needed here.

    // The seeks go through `PlayerManager`, not `AudioManager`: it closes the open listening
    // segment before the jump and reopens it at the target, so a chapter jump is never
    // counted as listened content.

    private func seekToPreviousChapter() {
        guard let chapters = chapterCoordinator?.visibleChapters, !chapters.isEmpty,
              let player = playerManager else {
            logger.debug("CarPlay: no chapters available for previous-chapter seek")
            return
        }
        let pos = player.currentPosition
        let currentIdx = chapters.lastIndex(where: { $0.startTime <= pos }) ?? 0
        // If within first 3s of current chapter, go to previous; otherwise restart current
        let targetIdx = (pos - chapters[currentIdx].startTime) < 3 ? max(0, currentIdx - 1) : currentIdx
        player.seek(to: chapters[targetIdx].startTime)
        logger.info("CarPlay seek to chapter: \(chapters[targetIdx].title)")
    }

    private func seekToNextChapter() {
        guard let chapters = chapterCoordinator?.visibleChapters, !chapters.isEmpty,
              let player = playerManager else {
            logger.debug("CarPlay: no chapters available for next-chapter seek")
            return
        }
        let pos = player.currentPosition
        let currentIdx = chapters.lastIndex(where: { $0.startTime <= pos }) ?? 0
        guard currentIdx + 1 < chapters.count else {
            logger.debug("Already at last chapter")
            return
        }
        player.seek(to: chapters[currentIdx + 1].startTime)
        logger.info("CarPlay seek to chapter: \(chapters[currentIdx + 1].title)")
    }
    
    // MARK: - Labeled Button Image
    
    /// Renders an SF Symbol with a text label below it into a single UIImage.
    /// `CPNowPlayingImageButton` doesn't support text labels, so we bake them into the image.
    private func labeledImage(systemName: String, label: String) -> UIImage {
        let size = CGSize(width: 54, height: 54)
        let renderer = UIGraphicsImageRenderer(size: size)
        return renderer.image { context in
            let iconConfig = UIImage.SymbolConfiguration(pointSize: 20, weight: .medium)
            if let icon = UIImage(systemName: systemName, withConfiguration: iconConfig) {
                let iconSize = icon.size
                let iconOrigin = CGPoint(x: (size.width - iconSize.width) / 2, y: 2)
                icon.draw(at: iconOrigin)
            }
            
            let paragraphStyle = NSMutableParagraphStyle()
            paragraphStyle.alignment = .center
            let attrs: [NSAttributedString.Key: Any] = [
                .font: UIFont.systemFont(ofSize: 11, weight: .semibold),
                .foregroundColor: UIColor.white,
                .paragraphStyle: paragraphStyle
            ]
            let textRect = CGRect(x: 0, y: 36, width: size.width, height: 18)
            (label as NSString).draw(in: textRect, withAttributes: attrs)
        }
    }
    
    // MARK: - Artwork Loading
    
    /// Generates a placeholder artwork image (podcast icon on a tinted background).
    private static let placeholderImage: UIImage = {
        let size = CGSize(width: 44, height: 44)
        let renderer = UIGraphicsImageRenderer(size: size)
        return renderer.image { ctx in
            UIColor.secondarySystemBackground.setFill()
            ctx.fill(CGRect(origin: .zero, size: size))
            let iconConfig = UIImage.SymbolConfiguration(pointSize: 18, weight: .medium)
            if let icon = UIImage(systemName: "mic.fill", withConfiguration: iconConfig) {
                let iconSize = icon.size
                let origin = CGPoint(x: (size.width - iconSize.width) / 2,
                                     y: (size.height - iconSize.height) / 2)
                icon.withTintColor(.tertiaryLabel, renderingMode: .alwaysOriginal)
                    .draw(at: origin)
            }
        }
    }()
    
    // MARK: - Artwork thumbnail decoding
    //
    // Covers in the wild are 1400–3000px and multi-MB. The code this replaced
    // decoded them full-resolution (`UIImage(data:)`) on the disk-cache and
    // network paths, on the main actor, and only THEN redrew them down to
    // 44×44 — the decode cost and peak memory were already paid before the
    // shrink, which is the same crash class as the widget-artwork OOM bug.
    // The fix decodes straight to the target size via ImageIO
    // (`kCGImageSourceThumbnailMaxPixelSize`) and never materializes a
    // full-resolution bitmap at all.

    /// Target size for CarPlay's own artwork decode: 88px on the longest side
    /// — 44pt @2x. This is a fixed multiplier, not `UIScreen.main.scale`: a
    /// CPListItem's image is drawn by the CarPlay head unit's own template
    /// chrome at a small, fixed slot size that has no relationship to the
    /// iPhone's screen scale (which varies 2x/3x across devices and says
    /// nothing about the car display). @2x is retina-sharp for a list glyph
    /// without over-decoding for it — the old code's `UIGraphicsImageRenderer`
    /// redraw implicitly used the *phone's* screen scale (up to 3x on current
    /// iPhones), decoding more pixels than any CarPlay screen could show.
    /// `nonisolated`: read from `loadAndDownsampleArtwork`, which runs off the
    /// main actor inside `Task.detached` — without this, reading a `static
    /// let` of a `@MainActor` class from that context is a compile error (or,
    /// if written as `await`, a silent hop back to the main actor that would
    /// defeat the point of the detached task).
    nonisolated static let thumbnailMaxPixelSize = 88

    /// CarPlay's own small thumbnail cache — deliberately SEPARATE from
    /// `ImageCacheStore.shared.cache`. That cache backs `CachedAsyncImage`'s
    /// full-resolution phone-UI rendering; storing 88px thumbnails there
    /// would make the phone app render blurry artwork. See the comment on
    /// `inFlightArtworkFetches` (near the top of this class) for the history
    /// of why a CarPlay-local cache is safe here and wasn't before.
    private static let thumbnailCache: NSCache<NSString, UIImage> = {
        let cache = NSCache<NSString, UIImage>()
        cache.countLimit = 200   // entries are tiny (~30KB decoded each)
        return cache
    }()

    /// Pure: decode `data` downsampled to `maxPixelSize` on its longest side
    /// via ImageIO (`WatchArtworkDownsampler`), wrapped at a fixed `scale: 2`
    /// so the resulting `UIImage.size` reads in points at the CarPlay target
    /// (e.g. an 88px decode reports as 44×44pt). Returns nil if `data` isn't
    /// decodable image data. Internal (not `private`) so it's directly unit
    /// testable — this is the one piece of the artwork loading that is a genuinely pure,
    /// synchronous function; the disk/network orchestration and the
    /// main-actor hop around it are not (see `CarPlayArtworkLoadingTests` /
    /// the task report for why). `nonisolated` for the same reason as
    /// `thumbnailMaxPixelSize` above — this must be callable synchronously
    /// from `loadAndDownsampleArtwork`'s off-main-actor context.
    nonisolated static func downsampledThumbnail(from data: Data, maxPixelSize: Int) -> UIImage? {
        guard let cgImage = WatchArtworkDownsampler.downsample(data: data, maxPixelSize: maxPixelSize) else {
            return nil
        }
        return UIImage(cgImage: cgImage, scale: 2, orientation: .up)
    }

    /// Disk IO + ImageIO decode, or — on a disk miss — a bounded (8s via
    /// `AudioManager.artworkRequest`) network fetch + ImageIO decode.
    /// `nonisolated` and called only from inside `Task.detached` (see
    /// `loadArtwork` below): this function and everything it calls run
    /// entirely off the main actor, with no implicit hop back mid-flight. The
    /// caller is responsible for applying the result on the main actor
    /// afterward.
    nonisolated private static func loadAndDownsampleArtwork(
        urlString: String, imageUrl: URL, logger: Logger
    ) async -> UIImage? {
        if let data = ImageCacheStore.shared.loadDataFromDisk(key: urlString),
           let thumbnail = downsampledThumbnail(from: data, maxPixelSize: thumbnailMaxPixelSize) {
            return thumbnail
        }

        do {
            let (data, _) = try await URLSession.shared.data(for: AudioManager.artworkRequest(for: imageUrl))
            guard let thumbnail = downsampledThumbnail(from: data, maxPixelSize: thumbnailMaxPixelSize) else {
                return nil
            }
            // Warm the SHARED disk cache with the raw bytes (no full-res
            // decode needed to do this) so the phone UI's CachedAsyncImage —
            // and a later CarPlay disk-hit — benefit from artwork CarPlay
            // fetched first, without CarPlay itself ever holding a full-res
            // decode in memory.
            ImageCacheStore.shared.saveDataToDisk(data, key: urlString)
            return thumbnail
        } catch {
            logger.debug("Failed to load artwork: \(error.localizedDescription)")
            return nil
        }
    }

    /// Load artwork asynchronously and set it on a CPListItem.
    /// Sets a placeholder immediately so artwork always appears on CarPlay,
    /// even when the async download is slow or items have already scrolled.
    private func loadArtwork(url: String?, into item: CPListItem) {
        // Always set a placeholder first — ensures artwork is never blank
        item.setImage(Self.placeholderImage)

        guard let urlString = url, let imageUrl = URL(string: urlString) else { return }
        let key = urlString as NSString

        // 1. CarPlay's own thumbnail cache — already downsampled to the
        // list-item target size; draw straight through, no redraw needed.
        if let cachedThumbnail = Self.thumbnailCache.object(forKey: key) {
            item.setImage(cachedThumbnail)
            return
        }

        // 2. Shared full-resolution memory cache, READ-ONLY (never written
        // here — see `Self.thumbnailCache`'s doc comment). If the phone UI
        // already decoded this artwork it is sitting here already, so this
        // stays a synchronous hit exactly like before thumbnails existed: redrawing an
        // already-decoded bitmap smaller is cheap — unlike the disk/network
        // paths below, there is no full-res decode-from-bytes to avoid here,
        // because the decode already happened for a reason unrelated to
        // CarPlay. Scale is pinned to 2 (not the phone's own screen scale) so
        // every thumbnail this cache holds is the same 88px/44pt regardless
        // of which path produced it.
        if let cached = ImageCacheStore.shared.cache.object(forKey: key) {
            let size = CGSize(width: 44, height: 44)
            let format = UIGraphicsImageRendererFormat.default()
            format.scale = 2
            let renderer = UIGraphicsImageRenderer(size: size, format: format)
            let resized = renderer.image { _ in cached.draw(in: CGRect(origin: .zero, size: size)) }
            Self.thumbnailCache.setObject(resized, forKey: key)
            item.setImage(resized)
            return
        }

        // 3. Join an in-flight fetch/decode for this URL if one is already
        // running — the queue-order hash made template rebuilds more frequent, so without this
        // a burst of rebuilds arriving before the first fetch resolves would
        // each spawn their own disk read or network request for the same
        // artwork. `Task.detached` so the disk IO + ImageIO decode (or the
        // network fetch) genuinely run off the main actor, not merely on an
        // unstructured `Task` that would inherit this method's MainActor
        // isolation and block it exactly as before.
        let task: Task<UIImage?, Never>
        if let existing = inFlightArtworkFetches[urlString] {
            task = existing
        } else {
            let logger = self.logger
            task = Task.detached {
                await Self.loadAndDownsampleArtwork(urlString: urlString, imageUrl: imageUrl, logger: logger)
            }
            inFlightArtworkFetches[urlString] = task
        }

        // 4. Await the shared task and apply the result to THIS item. This
        // `Task { }` (not detached) is created from `loadArtwork`, a
        // `@MainActor` method, so — unlike the `Task.detached` above — it
        // inherits the main-actor context: everything after `await
        // task.value` (the in-flight-dict cleanup, the thumbnail-cache write,
        // and `item.setImage`) resumes and runs on the main actor, which is
        // where `CPListItem` must be touched.
        Task { [weak item] in
            let thumbnail = await task.value
            inFlightArtworkFetches[urlString] = nil
            guard let thumbnail else { return }
            Self.thumbnailCache.setObject(thumbnail, forKey: key)
            item?.setImage(thumbnail)
        }
    }
}

// MARK: - CPInterfaceControllerDelegate

extension CarPlayService: CPInterfaceControllerDelegate {
    func templateWillAppear(_ aTemplate: CPTemplate, animated: Bool) {
        logger.debug("Template appearing: \(type(of: aTemplate))")
    }
    
    func templateDidAppear(_ aTemplate: CPTemplate, animated: Bool) {}
    func templateWillDisappear(_ aTemplate: CPTemplate, animated: Bool) {}
    func templateDidDisappear(_ aTemplate: CPTemplate, animated: Bool) {}
}

// MARK: - CPNowPlayingTemplateObserver (tappable podcast title)

extension CarPlayService: CPNowPlayingTemplateObserver {

    /// `nonisolated`: the SDK protocol isn't main-actor-annotated, so an
    /// isolated witness is a Swift 6 error. CarPlay delivers template
    /// callbacks on the main thread, but that is an empirical guarantee, not
    /// a typed one — so this hops with a `Task` rather than
    /// `MainActor.assumeIsolated`, which would trap (and end playback
    /// mid-drive) if the delivery ever moved. The callback returns nothing,
    /// so the hop costs the tap nothing.
    nonisolated func nowPlayingTemplateAlbumArtistButtonTapped(_ nowPlayingTemplate: CPNowPlayingTemplate) {
        Task { @MainActor [weak self] in
            self?.handleAlbumArtistTap()
        }
    }
}

extension CarPlayService {
    /// The album-artist tap: open the current item's podcast. Internal so the
    /// tests drive the resolution directly, without the observer witness.
    func handleAlbumArtistTap() {
        guard let url = audioManager?.currentItem?.podcastUrl,
              let podcast = podcastManager?.subscriptions.first(where: { $0.url == url }) else {
            logger.debug("Album-artist tap ignored — no subscribed podcast for the current item")
            return
        }
        showEpisodes(for: podcast)   // already pushes through the guarded push()
    }
}

// MARK: - CPTemplateApplicationSceneDelegate (Scene-based CarPlay)

class CarPlaySceneDelegate: UIResponder, CPTemplateApplicationSceneDelegate {
    func templateApplicationScene(
        _ templateApplicationScene: CPTemplateApplicationScene,
        didConnect interfaceController: CPInterfaceController
    ) {
        CarPlayService.shared.didConnect(interfaceController: interfaceController)
    }
    
    func templateApplicationScene(
        _ templateApplicationScene: CPTemplateApplicationScene,
        didDisconnectInterfaceController interfaceController: CPInterfaceController
    ) {
        CarPlayService.shared.didDisconnect()
    }
}
#endif // canImport(CarPlay)
