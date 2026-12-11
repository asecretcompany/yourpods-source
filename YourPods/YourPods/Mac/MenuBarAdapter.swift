#if os(macOS)
import YourPodsMenuBarKit

@MainActor protocol MenuBarSnapshotProviding {
    var barState: BarState { get }
    var panelContent: PanelContent { get }
}

@MainActor struct MenuBarActions {
    var play: (YourPodsMenuBarKit.QueueItem) -> Void
    var togglePlayPause: () -> Void
    var skipBy: (Double) -> Void
    var seek: (NowPlaying, Double) -> Void
    var skipEpisode: () -> Void
    var retry: () -> Void
    var openYourPods: () -> Void
    var openSettings: () -> Void
    var quit: () -> Void
    var close: () -> Void
}

@MainActor final class MenuBarAdapter {
    private let snapshot: any MenuBarSnapshotProviding
    private let controller: MenuBarController
    init(snapshot: any MenuBarSnapshotProviding, actions: MenuBarActions, controller: MenuBarController) {
        self.snapshot = snapshot
        self.controller = controller
        let model = controller.model
        model.onPlay = actions.play
        model.onTogglePlayPause = actions.togglePlayPause
        model.onSkipBy = actions.skipBy
        model.onSeek = actions.seek
        model.onSkipEpisode = actions.skipEpisode
        model.onRetry = actions.retry
        model.onOpenYourPods = actions.openYourPods
        model.onOpenSettings = actions.openSettings
        model.onQuit = actions.quit
        model.onClose = { [weak controller] in controller?.closePanel(); actions.close() }
    }
    func update() { controller.update(state: snapshot.barState, content: snapshot.panelContent) }
}
#endif
