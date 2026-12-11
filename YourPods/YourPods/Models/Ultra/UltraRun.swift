import Foundation

// MARK: - A run

/// A run of parts: a moment (one part) or a topic (1...6, in episode order), played on the segment seam.
///
/// Each part loads as its own segment item, `<clip id>#<n>`, so the engine's bound ends one part at a time and the
/// driver (`UltraRunPlayer`) decides what comes next. Ranges are whole seconds and half-open: a part plays from
/// `startSec` up to `endSec`. The time line the listener sees joins the parts (`joinedSeconds`), so a run of
/// 754–1201 s and 6020–6262 s reads 0:00 to 11:29, with one tick at 7:27 where the jump falls (`jumpTicks`).
///
/// `parts` is never empty and always valid by construction: the initializers are the only way in.
struct UltraRun: Sendable, Equatable {
    enum Kind: Sendable, Equatable { case moment, topic }

    let kind: Kind
    /// The server's `ultra-moment:<uuid>` or `ultra-topic:<uuid>`, verbatim.
    let clipId: String
    let title: String
    let parts: [UltraPart]

    private init(kind: Kind, clipId: String, title: String, parts: [UltraPart]) {
        self.kind = kind
        self.clipId = clipId
        self.title = title
        self.parts = parts
    }

    /// A moment is a run of one part. Nil when its range is empty, backwards or starts before zero.
    init?(moment: UltraMoment) {
        guard moment.startSec >= 0, moment.endSec > moment.startSec else { return nil }
        self.init(kind: .moment, clipId: moment.id, title: moment.title,
                  parts: [UltraPart(startSec: moment.startSec, endSec: moment.endSec)])
    }

    /// Nil when the topic's parts break the topic rules (`UltraTopic.partsAreValid`). The decoder
    /// already drops such a topic; this keeps a hand-built one from playing as anything else.
    init?(topic: UltraTopic) {
        guard UltraTopic.partsAreValid(topic.parts) else { return nil }
        self.init(kind: .topic, clipId: topic.id, title: topic.title, parts: topic.parts)
    }

    /// Nil when the clip's range breaks the rules a moment or a topic plays under. A clip pulled from the server
    /// with a missing range reads 0...0 and so fails here: it keeps its row but cannot play.
    init?(queueClip clip: QueueClip) {
        switch clip.kind {
        case .moment:
            guard clip.startSec >= 0, clip.endSec > clip.startSec else { return nil }
            self.init(kind: .moment, clipId: clip.id, title: clip.title,
                      parts: [UltraPart(startSec: clip.startSec, endSec: clip.endSec)])
        case .topic:
            guard let clipParts = clip.parts else { return nil }
            let parts = clipParts.map { UltraPart(startSec: $0.startSec, endSec: $0.endSec) }
            guard UltraTopic.partsAreValid(parts) else { return nil }
            self.init(kind: .topic, clipId: clip.id, title: clip.title, parts: parts)
        }
    }

    private func length(of part: UltraPart) -> Int { part.endSec - part.startSec }

    /// The parts' lengths added up: the length of the joined time line.
    var totalSec: Int { parts.reduce(0) { $0 + length(of: $1) } }

    /// The id of the segment item that plays part `index` (0-based): `<clip id>#<index + 1>`.
    func partItemId(_ index: Int) -> String { "\(clipId)#\(index + 1)" }

    /// The 0-based part a segment item id names, or nil for any other id (another clip, a part number out of
    /// range, a number written any way but the canonical one).
    func partIndex(forItemId id: String) -> Int? {
        let prefix = "\(clipId)#"
        guard id.hasPrefix(prefix), let number = Int(id.dropFirst(prefix.count)),
              number >= 1, number <= parts.count, partItemId(number - 1) == id else { return nil }
        return number - 1
    }

    /// Joined seconds (0...`totalSec`) for a position in the episode FILE inside part `index`. The position is
    /// clamped to the part, and an index outside the run reads the nearest part.
    func joinedSeconds(part index: Int, filePosition: TimeInterval) -> TimeInterval {
        let i = min(max(index, 0), parts.count - 1)
        let part = parts[i]
        let before = parts[..<i].reduce(0) { $0 + length(of: $1) }
        let inPart = filePosition.isNaN
            ? 0 : min(max(filePosition - Double(part.startSec), 0), Double(length(of: part)))
        return Double(before) + inPart
    }

    /// The part and file position a joined time lands in, clamped to 0...`totalSec`. A time on a boundary lands at
    /// the NEXT part's start (the half-open rule), and `totalSec` itself lands at the last part's end, which the
    /// player reads as the end of the part.
    func location(forJoined seconds: TimeInterval) -> (part: Int, fileSec: TimeInterval) {
        let joined = seconds.isNaN ? 0 : min(max(seconds, 0), Double(totalSec))
        var passed = 0.0
        for (index, part) in parts.enumerated() {
            let length = Double(length(of: part))
            if joined < passed + length { return (index, Double(part.startSec) + (joined - passed)) }
            passed += length
        }
        guard let last = parts.last else { return (0, 0) }
        return (parts.count - 1, Double(last.endSec))
    }

    /// Joined seconds at which each part after the first begins: the ticks of the time line.
    var jumpTicks: [Int] {
        var running = 0
        return parts.dropLast().map { part in
            running += length(of: part)
            return running
        }
    }
}

// MARK: - The episode a run plays

/// The episode a run plays, as plain values: no SwiftData object travels into the player.
struct UltraRunSource: Sendable, Equatable {
    let episodeGuid: String
    let podcastUrl: String
    /// The enclosure URL, verbatim: a part plays the address the server measured, never a P3-stripped one.
    let audioUrl: String
    let episodeTitle: String
    let podcastTitle: String
    let artworkUrl: String?
    let durationSeconds: Int?
    /// The length Ultra measured for the episode's audio, when its results are held; nil otherwise.
    var measuredDurationSec: Int? = nil
}

extension UltraRunSource {
    /// Nil when the episode has no audio address.
    init?(episode: Episode) {
        self.init(episode: episode, measuredDurationSec: nil)
    }

    /// The episode with the length Ultra measured for it, which the run block compares with the loaded copy's. Nil when the episode has no
    /// audio address.
    init?(episode: Episode, measuredDurationSec: Int?) {
        guard let audioUrl = episode.audioUrl, !audioUrl.isEmpty else { return nil }
        self.init(episodeGuid: episode.guid, podcastUrl: episode.podcastUrl ?? "", audioUrl: audioUrl,
                  episodeTitle: episode.title, podcastTitle: episode.podcastTitle ?? "",
                  artworkUrl: episode.imageUrl ?? episode.podcast?.logoUrl,
                  durationSeconds: episode.durationSeconds, measuredDurationSec: measuredDurationSec)
    }

    /// The episode a clip row plays. Nil for an episode row or a row with no audio address. A clip that never
    /// knew its episode's guid names the episode by its audio URL, which is also what Episode Details resolves by.
    init?(queueItem item: QueueItem) {
        guard let clip = item.queueClip, !item.audioUrl.isEmpty else { return nil }
        self.init(episodeGuid: clip.episodeGuid ?? item.audioUrl, podcastUrl: item.podcastUrl, audioUrl: item.audioUrl,
                  episodeTitle: item.title, podcastTitle: item.podcastTitle, artworkUrl: item.artworkUrl,
                  durationSeconds: item.durationSeconds)
    }
}
