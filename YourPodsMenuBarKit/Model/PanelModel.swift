import Foundation
import Observation

/// Presentation state and app-routed actions, with no player or store.
@MainActor @Observable
public final class PanelModel {
    /// Creates an unwired presentation model. The app supplies all action closures.
    public init() {}

    public var content = PanelContent() {
        didSet {
            if let seekDrag, seekDrag.episode != seekTimeline?.episode { self.seekDrag = nil }
            if content != oldValue { onContentChange?() }
        }
    }

    private struct SeekDrag {
        let episode: NowPlaying
        let start: Double
        var preview: Double?
    }

    private var seekDrag: SeekDrag?
    private var seekTimeline: PanelContent.SeekTimeline? { content.nowPlaying?.seekTimeline }

    var seekPosition: Double? {
        guard let seekTimeline else { return nil }
        if let seekDrag, let position = seekTimeline.clamped(seekDrag.preview ?? seekDrag.start) {
            return position
        }
        return seekTimeline.position
    }
    public var selection = PanelSelection()

    public var hotKeyDisplay: String?

    /// The row the keyboard cursor is on, while it is showing and still in the queue.
    public var selectedRowID: String? {
        selection.activatableIndex(count: content.rows.count).map { content.rows[$0].id }
    }

    @ObservationIgnored var onContentChange: (() -> Void)?
    @ObservationIgnored public var onPlay: ((QueueItem) -> Void)?
    @ObservationIgnored public var onTogglePlayPause: (() -> Void)?
    @ObservationIgnored public var onRetry: (() -> Void)?
    @ObservationIgnored public var onSkipEpisode: (() -> Void)?
    @ObservationIgnored public var onSkipBy: ((Double) -> Void)?
    @ObservationIgnored public var onSeek: ((NowPlaying, Double) -> Void)?
    @ObservationIgnored public var onOpenYourPods: (() -> Void)?
    @ObservationIgnored public var onOpenSettings: (() -> Void)?
    @ObservationIgnored public var onQuit: (() -> Void)?
    @ObservationIgnored public var onClose: (() -> Void)?

    /// Clears stale keyboard selection and scrubbing when the panel opens or closes.
    public func prepareForDisplay() {
        seekDrag = nil
        selection.reset()
    }

    /// Routes a panel key to the app action or read-only cursor.
    @discardableResult
    public func handle(_ key: PanelKey) -> Bool {
        switch key {
        case .up:
            selection.move(by: -1, count: content.rows.count)
        case .down:
            selection.move(by: 1, count: content.rows.count)
        case .togglePlayPause:
            onTogglePlayPause?()
        case .escape:
            seekDrag = nil
            onClose?()
        case .activate:
            guard let index = selection.activatableIndex(count: content.rows.count),
                  let item = content.item(at: index) else { return true }
            play(item)
        }
        return true
    }

    /// Requests app playback of a selected row, then closes the panel.
    public func play(_ item: QueueItem) {
        onPlay?(item)
        onClose?()
    }

    /// Requests app-owned playback recovery.
    public func retry() { onRetry?() }
    /// Requests the app's next-episode action.
    public func skipEpisode() { onSkipEpisode?() }

    func beginSeek(for episode: NowPlaying) {
        guard let seekTimeline, seekTimeline.episode == episode else { return }
        seekDrag = SeekDrag(episode: episode, start: seekTimeline.position)
    }

    func previewSeek(to seconds: Double, for episode: NowPlaying) {
        guard seekDrag?.episode == episode, let position = seekTimeline?.clamped(seconds) else { return }
        seekDrag?.preview = position
    }

    @discardableResult
    func finishSeek(for episode: NowPlaying) -> Double? {
        guard let drag = seekDrag, drag.episode == episode else { return nil }
        seekDrag = nil
        guard let position = drag.preview else { return nil }
        return seek(to: position, for: episode)
    }

    /// Requests an absolute seek for the episode currently shown and returns the dispatched position.
    @discardableResult
    public func seek(to seconds: Double, for episode: NowPlaying) -> Double? {
        guard let seekTimeline, seekTimeline.episode == episode,
              let position = seekTimeline.clamped(seconds), let onSeek else { return nil }
        onSeek(episode, position)
        return position
    }

    /// Requests an app-owned seek by the signed interval.
    public func skip(_ seconds: Int, _ direction: SkipInterval.Direction) {
        onSkipBy?(SkipInterval.offset(seconds, direction))
    }
}
