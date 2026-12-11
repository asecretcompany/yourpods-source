import Foundation

// MARK: - A clip in Up Next

/// One range of a topic clip, in whole seconds into the episode's audio. Half-open, like `UltraPart`.
struct QueueClipPart: Codable, Equatable, Hashable, Sendable {
    let startSec: Int
    let endSec: Int
}

/// What makes an Up Next row a clip: a moment or a topic of an unlocked Ultra episode.
///
/// A clip row is a `QueueItem` whose `queueClip` is set and whose `id` is `clip.id` (`QueueRowKey`), so one
/// episode can hold its own row and any number of clip rows. The clip is a durable snapshot like the rest of
/// the item: it round-trips by `id`, and the server's own moment or topic row is the authority for its range.
/// Seconds are whole `Int`s, as `UltraPart` and `UltraMoment` are.
struct QueueClip: Codable, Equatable, Sendable {
    enum Kind: String, Codable, Sendable { case moment, topic }

    /// The server's `ultra-moment:<uuid>` or `ultra-topic:<uuid>`, verbatim.
    let id: String
    let kind: Kind
    let title: String
    /// The outer bounds: a moment's own range, a topic's first part start to last part end.
    let startSec: Int
    let endSec: Int
    /// A topic's ranges, in episode order; nil for a moment.
    let parts: [QueueClipPart]?
    /// The episode's feed guid; nil when unknown (a web add that omitted it).
    let episodeGuid: String?

    /// Nil for an empty id or one with neither Ultra prefix; `kind` comes from the prefix.
    init?(id: String, title: String, startSec: Int, endSec: Int, parts: [QueueClipPart]?, episodeGuid: String?) {
        if id.hasPrefix(QueueItem.ultraMomentIdPrefix) {
            kind = .moment
        } else if id.hasPrefix(QueueItem.ultraTopicIdPrefix) {
            kind = .topic
        } else {
            return nil
        }
        self.id = id
        self.title = title
        self.startSec = startSec
        self.endSec = endSec
        self.parts = parts
        self.episodeGuid = episodeGuid
    }

    /// The clip a run plays. Outer bounds run from the first part's start to the last part's end; only a topic
    /// keeps its parts.
    init(run: UltraRun, episodeGuid: String?) {
        id = run.clipId
        kind = run.kind == .moment ? .moment : .topic
        title = run.title
        startSec = run.parts.first?.startSec ?? 0
        endSec = run.parts.last?.endSec ?? 0
        parts = run.kind == .topic ? run.parts.map { QueueClipPart(startSec: $0.startSec, endSec: $0.endSec) } : nil
        self.episodeGuid = episodeGuid
    }

    /// What the listener hears: a moment's length, a topic's parts added up (its outer span when it has none).
    /// Never below 0.
    var listenSeconds: Int {
        switch kind {
        case .moment:
            return max(0, endSec - startSec)
        case .topic:
            guard let parts else { return max(0, endSec - startSec) }
            return parts.reduce(0) { $0 + max(0, $1.endSec - $1.startSec) }
        }
    }
}

// MARK: - Text

/// How a clip's times read, in one place so a row, its VoiceOver value and a share card agree.
enum QueueClipText {
    /// `m:ss` below an hour, `h:mm:ss` from an hour on. A negative time reads 0.
    static func time(_ seconds: Int) -> String {
        let total = max(0, seconds)
        let (hours, minutes, secs) = (total / 3600, total % 3600 / 60, total % 60)
        return hours > 0
            ? String(format: "%d:%02d:%02d", hours, minutes, secs)
            : String(format: "%d:%02d", minutes, secs)
    }

    /// `1:50–35:00`, joined by an en dash.
    static func range(startSec: Int, endSec: Int) -> String {
        time(startSec) + "\u{2013}" + time(endSec)
    }

    static func range(_ clip: QueueClip) -> String {
        range(startSec: clip.startSec, endSec: clip.endSec)
    }

    /// The listening length, spelled out for the locale (`10 min, 10 sec`).
    static func length(_ clip: QueueClip) -> String {
        Duration.seconds(clip.listenSeconds)
            .formatted(.units(allowed: [.hours, .minutes, .seconds], width: .abbreviated))
    }
}

// MARK: - Row identity

/// The identity of an Up Next row. An episode and each of its clips are different rows even though they share
/// one `audioUrl`, so anything that tells rows apart (list identity, removal, reorder) keys on this, never on
/// the episode's guid or url.
enum QueueRowKey {
    static func of(_ item: QueueItem) -> String { item.queueClip?.id ?? item.id }
}
