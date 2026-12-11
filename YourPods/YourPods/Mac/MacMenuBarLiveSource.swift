#if os(macOS)
import AppKit
import SwiftUI
import Observation
import ImageIO
import os
import UniformTypeIdentifiers
import YourPodsMenuBarKit

/// Pure projection of app-owned playback values into the status glyph.
nonisolated enum MacMenuBarSnapshot {
    static func status(hasCurrent: Bool, playing: Bool, buffering: Bool,
                       playbackError: Bool, syncAttention: Bool) -> BarStatus {
        if playbackError { return .error }
        if buffering { return .buffering }
        if hasCurrent { return playing ? .playing : .paused }
        return syncAttention ? .needsAttention : .idle
    }
}

/// When the menu-bar panel's content has to be rebuilt.
///
/// `PanelContent.make` sorts and maps the whole Up Next queue and formats the time readouts, and playback
/// ticks twice a second. Only an open panel shows its content, so a closed panel rebuilds nothing: opening it
/// forces one rebuild first. While open, a rebuild happens when something it shows has changed. The elapsed
/// readout prints whole seconds, so a position moving inside the same second is not a change.
nonisolated struct MacMenuBarPanelContentGate {
    private struct Key: Equatable {
        var state: PanelState
        var skipForward: Int
        var skipBackward: Int
    }
    private var last: Key?

    /// - Parameter forced: the panel is about to open and must see current content, whatever it last saw.
    mutating func shouldRebuild(input: PanelState, skipForward: Int, skipBackward: Int,
                                panelOpen: Bool, forced: Bool) -> Bool {
        guard panelOpen || forced else { return false }
        var shown = input
        // Clock ticks within a displayed second can be coalesced. Keep the precise slider endpoint.
        shown.positionSec = input.positionSec.isFinite ? input.positionSec.rounded(.down) : 0
        shown.durationSec = input.durationSec.isFinite ? input.durationSec : 0
        let key = Key(state: shown, skipForward: skipForward, skipBackward: skipBackward)
        guard forced || key != last else { return false }
        last = key
        return true
    }
}

/// The only menu-bar object that reads app services. It never owns a second player.
@MainActor final class MacMenuBarLiveSource: MenuBarSnapshotProviding {
    private static let logger = Logger(subsystem: "com.yourpods", category: "menu-bar")
    let controller: MenuBarController
    private let player: PlayerManager
    private let podcast: PodcastManager
    private let settings: SettingsManager
    private let refocus = MacPanelRefocus(isRunningTests: false)
    private var adapter: MenuBarAdapter?
    private var input = PanelState()
    private(set) var barState = BarState()
    private(set) var panelContent = PanelContent()
    private var active = false
    private var generation = 0
    private var artworkKey: String?
    private var artworkTask: Task<Void, Never>?
    private var forward = 30, backward = 15
    private var panelGate = MacMenuBarPanelContentGate()

    init(player: PlayerManager, podcast: PodcastManager, settings: SettingsManager,
         openYourPods: @escaping () -> Void, openSettings: @escaping () -> Void) {
        self.player = player; self.podcast = podcast; self.settings = settings
        let menuSettings = settings.menuBarSettings
        barState.settings = menuSettings
        controller = MenuBarController(state: BarState(), content: PanelContent(), model: PanelModel(),
            settings: menuSettings)
        let actions = MenuBarActions(play: { [weak player] selected in
            guard let player, let item = player.queue.first(where: {
                $0.id == selected.episodeGuid && $0.audioUrl == selected.episodeUrl && $0.podcastUrl == selected.podcastUrl
            }) else { return }
            if item.isClipRow {
                Task { await player.audioManager.playEpisode(item, initialPosition: TimeInterval(item.positionSeconds), preserveCurrent: true) }
            } else {
                player.playExplicitQueueItem(item, preserveCurrent: true,
                    requiringCurrentRequest: { player.queue.contains { $0.matchesExactSource(item) } })
            }
        }, togglePlayPause: { [weak player, weak settings] in
            guard let player, let settings else { return }
            PlaybackMenuCommand.playPause.perform(player: player, settings: settings)
        }, skipBy: { [weak player] in player?.seekRelative(seconds: $0) },
        seek: { [weak player] episode, seconds in
            guard let player else { return }
            var live = PanelState()
            Self.updatePlaybackState(&live, player: player, current: player.audioManager.currentItem)
            guard let timeline = PanelContent.seekTimeline(from: live), timeline.episode == episode,
                  seconds.isFinite, (0...timeline.duration).contains(seconds) else {
                Self.logger.debug("Discarded a menu bar seek after the playback timeline changed")
                return
            }
            player.seek(to: seconds)
        },
        skipEpisode: { [weak player] in player?.skipToNext() },
        retry: { [weak player] in
            guard let player, let item = player.audioManager.currentItem else { return }
            let position = player.currentPosition
            Task { await player.audioManager.playEpisode(item, initialPosition: position) }
        }, openYourPods: openYourPods, openSettings: openSettings,
        quit: { NSApp.terminate(nil) }, close: {})
        adapter = MenuBarAdapter(snapshot: self, actions: actions, controller: controller)
        controller.onPanelRefocus = { [weak self] in self?.requestRefocus() }
    }

    func start() {
        guard !active, NSClassFromString("XCTestCase") == nil else { return }
        active = true
        observeQueue(); observeSync(); observePreferences(); observePlayback()
    }
    func stop() {
        active = false; generation += 1
        artworkTask?.cancel(); artworkTask = nil
        refocus.stop(); adapter = nil
        controller.onPanelRefocus = nil
    }

    isolated deinit { stop() }

    /// Panel opens share the foreground pull stamp, but never ask for RSS/full sync.
    func requestRefocus() {
        guard active else { return }
        // The panel is about to open (the kit calls this first), and a closed panel is not kept current.
        publish(panelOpening: true)
        let service = BackgroundRefreshService.shared
        let now = Date()
        let coalesced = service.lastNowPlayingRefocusPullDate.map {
            now.timeIntervalSince($0) < SyncLifecyclePolicy.macNowPlayingRefocusCoalesce
        } ?? false
        // Not while a 429's Retry-After is running: the panel's pull is a request like any other (gap5-3).
        let eligible = settings.activeProfile?.profileType == .yourpodsPro && podcast.currentSyncClient != nil
            && !podcast.syncBackoff.isBlocked()
        // C10: never alongside the launch pull either; it restores now-playing itself.
        refocus.request(eligible: eligible, pipelineInFlight: podcast.hasSyncPipelineInFlight || player.isLaunchPullInFlight,
            coalesced: coalesced, stamp: { service.lastNowPlayingRefocusPullDate = now },
            pull: { [weak player] in
                guard let player, !Task.isCancelled else { return }
                await player.refreshFromServerForPanel()
            })
    }

    private static func updatePlaybackState(_ state: inout PanelState, player: PlayerManager, current: QueueItem?) {
        let audio = player.audioManager
        state.hasLocalPlayback = current != nil
        state.currentTitle = current?.title ?? ""
        state.currentShow = current?.podcastTitle ?? ""
        state.nowPlaying = current.map {
            NowPlaying(url: $0.audioUrl, guid: $0.id, isClip: $0.isUltraRunPart,
                       podcastURL: $0.podcastUrl, selectionRevision: audio.committedSelectionRevision)
        }
        state.canSeekCurrentEpisode = audio.hasLiveSeekableItem && !player.isPlaylistPlaybackActive
        state.positionSec = player.currentPosition
        state.durationSec = player.currentDuration
        state.isPlaying = player.isPlaying
        state.playbackError = player.errorMessage
        state.isLoading = player.isBuffering
    }

    private func observePlayback() {
        guard active else { return }
        let token = generation
        withObservationTracking {
            let current = player.audioManager.currentItem
            Self.updatePlaybackState(&input, player: player, current: current)
            barState.status = MacMenuBarSnapshot.status(hasCurrent: current != nil, playing: input.isPlaying,
                buffering: input.isLoading, playbackError: input.playbackError != nil, syncAttention: !input.errorKind.isEmpty)
            barState.title = input.currentTitle
            barState.positionSec = input.positionSec; barState.durationSec = input.durationSec
            loadArtwork(current?.artworkUrl ?? current?.fallbackArtworkUrl)
        } onChange: { [weak self] in
            Task { @MainActor [weak self] in
                guard let self, self.active, token == self.generation else { return }
                self.observePlayback()
            }
        }
        publish()
    }
    private func observeQueue() {
        guard active else { return }
        let token = generation
        withObservationTracking {
            guard player.audioManager.queueRestorationState == .ready else { return }
            input.queue = player.queue.enumerated().map { index, item in
                YourPodsMenuBarKit.QueueItem(title: item.upNextTitle, podcastTitle: item.podcastTitle,
                    episodeUrl: item.audioUrl, podcastUrl: item.podcastUrl, episodeGuid: item.id,
                    artUrl: item.artworkUrl, durationSec: item.durationSeconds.map(Double.init),
                    positionSec: Double(item.positionSeconds), sortOrder: Double(index), isClip: item.isClipRow)
            }
        } onChange: { [weak self] in
            Task { @MainActor [weak self] in
                guard let self, self.active, token == self.generation else { return }
                self.observeQueue()
            }
        }
        publish()
    }
    private func observeSync() {
        guard active else { return }
        let token = generation
        withObservationTracking {
            input.errorKind = podcast.lastSyncError == nil ? "" : "sync"
        } onChange: { [weak self] in
            Task { @MainActor [weak self] in
                guard let self, self.active, token == self.generation else { return }
                self.observeSync()
            }
        }
        publish()
    }
    private func observePreferences() {
        guard active else { return }
        let token = generation
        withObservationTracking {
            // The loaded show's distances, else the globals: observed here, so a show change rebuilds the panel.
            forward = player.audioManager.skipIntervals.forward; backward = player.audioManager.skipIntervals.backward
            barState.settings = settings.menuBarSettings
            switch settings.appearance {
            case .system: controller.setAppearance(nil)
            case .light: controller.setAppearance(NSAppearance(named: .aqua))
            case .dark: controller.setAppearance(NSAppearance(named: .darkAqua))
            }
        } onChange: { [weak self] in
            Task { @MainActor [weak self] in
                guard let self, self.active, token == self.generation else { return }
                self.observePreferences()
            }
        }
        publish()
    }
    private func publish(panelOpening: Bool = false) {
        let queueReady = player.audioManager.queueRestorationState == .ready
        // A listener-selected player may publish its live status while the saved queue is pending.
        // The panel keeps its previous queue until restoration provides an authoritative replacement.
        guard queueReady || (player.audioManager.playbackObservedThisLaunch && input.hasLocalPlayback) else { return }
        barState.status = MacMenuBarSnapshot.status(hasCurrent: input.hasLocalPlayback,
            playing: input.isPlaying, buffering: input.isLoading,
            playbackError: input.playbackError != nil, syncAttention: !input.errorKind.isEmpty)
        if queueReady, panelGate.shouldRebuild(input: input, skipForward: forward, skipBackward: backward,
                                   panelOpen: controller.isPanelOpen, forced: panelOpening) {
            panelContent = .make(from: input, skipForwardSec: forward, skipBackwardSec: backward)
        }
        adapter?.update()
    }

    private func loadArtwork(_ key: String?) {
        guard key != artworkKey else { return }
        artworkKey = key
        artworkTask?.cancel(); artworkTask = nil
        input.artworkData = nil
        guard let key, let url = URL(string: key) else { return }
        let token = generation
        artworkTask = Task { [weak self] in
            let data = await Self.thumbnail(key: key, url: url)
            guard let self, !Task.isCancelled, self.active, token == self.generation, self.artworkKey == key else { return }
            self.input.artworkData = data
            self.publish()
        }
    }

    /// Raw shared-cache IO and ImageIO thumbnail decoding stay off the UI actor.
    nonisolated private static func thumbnail(key: String, url: URL) async -> Data? {
        let work = Task.detached(priority: .utility) { () -> Data? in
            var raw = ImageCacheStore.shared.loadDataFromDisk(key: key)
            if raw == nil {
                guard !Task.isCancelled else { return nil }
                raw = try? await URLSession.shared.data(for: AudioManager.artworkRequest(for: url)).0
                if let raw, !Task.isCancelled { ImageCacheStore.shared.saveDataToDisk(raw, key: key) }
            }
            guard !Task.isCancelled, let raw,
                  let source = CGImageSourceCreateWithData(raw as CFData, [kCGImageSourceShouldCache: false] as CFDictionary),
                  let image = CGImageSourceCreateThumbnailAtIndex(source, 0, [
                    kCGImageSourceCreateThumbnailFromImageAlways: true,
                    kCGImageSourceCreateThumbnailWithTransform: true,
                    kCGImageSourceShouldCacheImmediately: true,
                    kCGImageSourceThumbnailMaxPixelSize: 112] as CFDictionary) else { return nil }
            let encoded = NSMutableData()
            guard let destination = CGImageDestinationCreateWithData(encoded, UTType.png.identifier as CFString, 1, nil) else { return nil }
            CGImageDestinationAddImage(destination, image, nil)
            return CGImageDestinationFinalize(destination) ? encoded as Data : nil
        }
        return await withTaskCancellationHandler { await work.value } onCancel: { work.cancel() }
    }
}

/// The SwiftUI main scene supplies its actual window and scene actions to the app owner.
struct MacMenuBarWindowHost: ViewModifier {
    let lifecycle: MacMenuBarLifecycle
    let gate: MacFeatureGate
    let settings: SettingsManager
    @State private var mainWindowVisible = false
    @State private var hintPresented = false
    @State private var hintDismissed = false
    @Environment(\.openWindow) private var openWindow
    @Environment(\.openSettings) private var openSettings
    private var discovery: MacMenuBarDiscovery {
        MacMenuBarDiscovery(seen: { settings.menuBarDiscoverySeen },
                            markSeen: { settings.menuBarDiscoverySeen = true },
                            tipsEnabled: { settings.tipsEnabled })
    }
    func body(content: Content) -> some View {
        content.background {
            MacMenuBarWindowProbe(lifecycle: lifecycle, visibilityChanged: { mainWindowVisible = $0 }).frame(width: 0, height: 0)
        }.overlay(alignment: .top) {
            if mainWindowVisible, lifecycle.controller?.isVisible == true,
               !hintDismissed, settings.tipsEnabled, hintPresented || discovery.shouldPresent(statusVisible: lifecycle.controller?.isVisible == true, mainWindowVisible: mainWindowVisible) {
                MacMenuBarDiscoveryHint(heldShortcut: lifecycle.controller?.model.hotKeyDisplay,
                    dismiss: { hintDismissed = true })
                    .onAppear {
                        if discovery.didAppear(statusVisible: lifecycle.controller?.isVisible == true,
                                               mainWindowVisible: lifecycle.isMainWindowVisible) {
                            hintPresented = true
                        }
                    }
            }
        }.onAppear {
            lifecycle.recreateMainWindow = { openWindow(id: "main") }
            lifecycle.showSettings = { openSettings() }
            lifecycle.startObserving(gate: gate)
        }
    }
}
private struct MacMenuBarWindowProbe: NSViewRepresentable {
    let lifecycle: MacMenuBarLifecycle
    let visibilityChanged: (Bool) -> Void
    func makeNSView(context: Context) -> Probe { Probe(lifecycle: lifecycle, visibilityChanged: visibilityChanged) }
    func updateNSView(_ view: Probe, context: Context) {}
    static func dismantleNSView(_ view: Probe, coordinator: ()) { view.detach() }
    final class Probe: NSView {
        weak var lifecycle: MacMenuBarLifecycle?
        weak var attached: NSWindow?
        private let visibilityChanged: (Bool) -> Void
        private var observers: [NSObjectProtocol] = []
        init(lifecycle: MacMenuBarLifecycle, visibilityChanged: @escaping (Bool) -> Void) {
            self.lifecycle = lifecycle; self.visibilityChanged = visibilityChanged
            super.init(frame: .zero); setAccessibilityElement(false)
        }
        required init?(coder: NSCoder) { nil }
        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            detach()
            guard let window else { return }
            attached = window; lifecycle?.mainWindow = window
            for name in [NSWindow.didChangeOcclusionStateNotification, NSWindow.didMiniaturizeNotification,
                         NSWindow.didDeminiaturizeNotification, NSWindow.willCloseNotification] {
                observers.append(NotificationCenter.default.addObserver(forName: name, object: window, queue: .main) { [weak self] _ in
                    Task { @MainActor [weak self] in self?.reportVisibility() }
                })
            }
            for name in [NSApplication.didHideNotification, NSApplication.didUnhideNotification] {
                observers.append(NotificationCenter.default.addObserver(forName: name, object: NSApp, queue: .main) { [weak self] _ in
                    Task { @MainActor [weak self] in self?.reportVisibility() }
                })
            }
            Task { @MainActor [weak self] in self?.reportVisibility() }
        }
        private func reportVisibility() {
            visibilityChanged(attached?.isVisible == true && attached?.isMiniaturized == false && !NSApp.isHidden)
        }
        func detach() {
            for observer in observers { NotificationCenter.default.removeObserver(observer) }
            observers.removeAll()
            // Deferring the SwiftUI state update avoids mutating it during representable layout.
            let visibilityChanged = visibilityChanged
            Task { @MainActor in visibilityChanged(false) }
            if lifecycle?.mainWindow === attached { lifecycle?.mainWindow = nil }
            attached = nil
        }
        isolated deinit { detach() }
    }
}
#endif
