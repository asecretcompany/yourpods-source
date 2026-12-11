import Foundation

/// Account-free input and read-only display snapshots for the panel.
nonisolated public struct PanelState: Sendable, Equatable {
    /// Creates the panel's input snapshot from app-owned state.
    public init(errorKind: String = "", isLoading: Bool = false, hasLocalPlayback: Bool = false,
                isPlaying: Bool = false, currentTitle: String = "", currentShow: String = "",
                positionSec: Double = 0, durationSec: Double = 0, queue: [QueueItem] = [],
                nowPlaying: NowPlaying? = nil, playbackError: String? = nil,
                canSeekCurrentEpisode: Bool = false) {
        self.errorKind = errorKind
        self.isLoading = isLoading
        self.hasLocalPlayback = hasLocalPlayback
        self.isPlaying = isPlaying
        self.currentTitle = currentTitle
        self.currentShow = currentShow
        self.positionSec = positionSec
        self.durationSec = durationSec
        self.queue = queue
        self.nowPlaying = nowPlaying
        self.playbackError = playbackError
        self.canSeekCurrentEpisode = canSeekCurrentEpisode
    }

    public var artworkData: Data?
    public var errorKind = ""
    public var isLoading = false
    public var hasLocalPlayback = false
    public var isPlaying = false
    public var currentTitle = ""
    public var currentShow = ""
    public var positionSec: Double = 0
    public var durationSec: Double = 0
    public var queue: [QueueItem] = []
    public var nowPlaying: NowPlaying?
    public var playbackError: String?
    public var canSeekCurrentEpisode = false
}

nonisolated public struct PanelContent: Sendable, Equatable {
    /// Creates an empty display snapshot; derive populated content with make(from:…).
    public init() {}

    public enum Notice: Sendable, Equatable {
        case error(kind: String, copy: String)
    }

    /// The live episode and its absolute seek range in seconds.
    public struct SeekTimeline: Sendable, Equatable {
        public let episode: NowPlaying
        public let position: Double
        public let duration: Double

        func clamped(_ seconds: Double) -> Double? {
            guard seconds.isFinite else { return nil }
            return min(max(0, seconds), duration)
        }
    }

    public struct NowPlayingCard: Sendable, Equatable {
        public var artworkData: Data? = nil
        public var heading: String
        public var title: String
        public var showName: String
        public var progress: Double
        public var elapsed: String
        public var remaining: String
        public var hasDuration: Bool
        public var isPlaying: Bool
        public var errorMessage: String?
        public var skipForwardSec: Int
        public var skipBackwardSec: Int
        public var canSkip: Bool
        public var seekTimeline: SeekTimeline?
    }

    public struct Row: Sendable, Equatable, Identifiable {
        public var id: String
        public var title: String
        public var showName: String
        public var item: QueueItem
    }

    public var notice: Notice?
    public var nowPlaying: NowPlayingCard?
    public private(set) var rows: [Row] = []
    public var emptyQueueMessage: String?

    /// Returns the read-only row item, or nil outside the current queue.
    public func item(at index: Int) -> QueueItem? {
        rows.indices.contains(index) ? rows[index].item : nil
    }

    /// Returns a seek range only for a live, identified episode with a known duration.
    public static func seekTimeline(from state: PanelState) -> SeekTimeline? {
        guard state.hasLocalPlayback, state.canSeekCurrentEpisode, state.playbackError == nil,
              let episode = state.nowPlaying, !episode.isClip,
              nonEmpty(episode.guid) != nil || nonEmpty(episode.url) != nil,
              state.durationSec.isFinite, state.durationSec > 0 else { return nil }
        let position = state.positionSec.isFinite ? min(max(0, state.positionSec), state.durationSec) : 0
        return SeekTimeline(episode: episode, position: position, duration: state.durationSec)
    }

    /// Derives display content and injected skip intervals from an app snapshot.
    public static func make(from state: PanelState,
                     skipForwardSec: Int = SkipInterval.defaultForwardSeconds,
                     skipBackwardSec: Int = SkipInterval.defaultBackwardSeconds) -> PanelContent {
        var content = PanelContent()

        if !state.errorKind.isEmpty {
            content.notice = .error(kind: state.errorKind, copy: Model.errorCopy(state.errorKind))
        }

        if !state.currentTitle.isEmpty {
            content.nowPlaying = NowPlayingCard(
                artworkData: state.artworkData,
                heading: state.hasLocalPlayback ? KitLocalization.text("Now Playing") : KitLocalization.text("Pick up where you left off"),
                title: state.currentTitle,
                showName: state.currentShow,
                progress: Model.progressFraction(position: state.positionSec,
                                                 duration: state.durationSec),
                elapsed: "\(Model.formatTime(state.positionSec)) / \(Model.formatTime(state.durationSec))",
                remaining: Model.remainingLabel(position: state.positionSec,
                                                duration: state.durationSec),
                hasDuration: state.durationSec.isFinite && state.durationSec > 0,
                isPlaying: state.isPlaying && state.playbackError == nil,
                errorMessage: state.playbackError,
                skipForwardSec: min(max(skipForwardSec, 1), 300),
                skipBackwardSec: min(max(skipBackwardSec, 1), 300),
                canSkip: state.hasLocalPlayback && state.playbackError == nil,
                seekTimeline: seekTimeline(from: state))
        }

        let items = Model.selectUpNext(Model.sortQueue(state.queue), current: state.nowPlaying)
        var seen = Set<String>()
        content.rows = items.enumerated().map { index, item in
            let base = nonEmpty(item.episodeGuid) ?? nonEmpty(item.episodeUrl) ?? "row-\(index)"
            var id = base
            var collision = 0
            // Feed IDs are opaque: even a generated suffix may already be in use.
            while !seen.insert(id).inserted {
                id = collision == 0 ? "\(base)#\(index)" : "\(base)#\(index)#\(collision)"
                collision += 1
            }
            return Row(id: id,
                       title: Model.episodeLabel(item),
                       showName: item.podcastTitle ?? "",
                       item: item)
        }

        if content.rows.isEmpty && state.errorKind.isEmpty {
            content.emptyQueueMessage = state.queue.isEmpty
                ? KitLocalization.text("Up Next is empty")
                : KitLocalization.text("Nothing after this one.")
        }
        return content
    }

    private static func nonEmpty(_ value: String?) -> String? {
        guard let value, !value.isEmpty else { return nil }
        return value
    }
}
