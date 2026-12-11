import Foundation

/// A range of the episode in seconds: a topic part or a moment (web `Span`).
struct UltraMapSpan: Equatable, Sendable { var startSec: Double; var endSec: Double }

/// A span's place on a track, as fractions of the length (web `Box`, in fractions not percent).
struct UltraMapBox: Equatable, Sendable { var left: Double; var width: Double }

/// Which edge a box is pinned by (web `pinStyle`). The payload is the inset from that edge, 0...1.
enum UltraMapPin: Equatable, Sendable { case leading(Double), trailing(Double) }

/// A span cut at the playhead (web `splitAtPlayhead`).
struct UltraMapPiece: Equatable, Sendable { var span: UltraMapSpan; var heard: Bool }

struct UltraMapLaneStyle: Equatable, Sendable { let height: Double; let numbered: Bool }

enum UltraMapRows: Equatable, Sendable { case all, topics, moments }

/// What the map says about itself (web `UltraEpisodeMap.tsx`'s summary line): which rows are drawn, how many
/// of each, and the seconds they cover inside the episode.
struct UltraMapSummary: Equatable, Sendable {
    let showTopics: Bool, showMoments: Bool
    let topicCount: Int, momentCount: Int
    let topicSeconds: Double, momentSeconds: Double      // clipped sums
    let length: Double
}

/// The geometry of the Ultra episode map and the clip bar's episode strip, ported from the web's
/// episode map code: where a span sits on an episode-length track, the time axis,
/// the lanes, and the heard/unheard split at the playhead. Foundation only, plain values, no actor: a
/// function of its arguments. Lengths and positions are `Double` seconds; fractions are `0...1`. The view
/// applies point minimums and pins through `frame`.
enum UltraEpisodeMap {
    /// A step this close to the end (as a share of the length) is dropped (web `END_GAP`).
    private static let endGap = 0.4
    /// A step shorter than this share of the length doubles (web `MIN_STEP`).
    private static let minStep = 0.3

    /// First candidate that is finite and above zero, else nil (web `firstLength`).
    static func firstLength(_ candidates: [Double?]) -> Double? {
        for case let candidate? in candidates where candidate.isFinite && candidate > 0 { return candidate }
        return nil
    }

    /// Fractions of `length`; a span past the end is clipped, one starting at or after the end, empty or
    /// backwards is nil, a negative start reads as 0 (web `spanBox`).
    static func box(_ span: UltraMapSpan, length: Double) -> UltraMapBox? {
        let start = max(0, span.startSec)
        let end = min(span.endSec, length)
        if start >= length || end <= start { return nil }
        return UltraMapBox(left: start / length, width: (end - start) / length)
    }

    /// `.leading(left)` when `left <= 0.5`; else `.trailing(max(0, 1 - (left + width)))` (web `pinStyle`).
    static func pin(_ box: UltraMapBox) -> UltraMapPin {
        // Clamped: the sum of two fractions can land a hair past 1, and a negative inset would cross the edge.
        box.left <= 0.5 ? .leading(box.left) : .trailing(max(0, 1 - (box.left + box.width)))
    }

    /// The drawn rectangle on a track `trackWidth` wide, in points. The width is
    /// `max(box.width * trackWidth, minWidth)`; a `.leading` box grows to the right, a `.trailing` box to the
    /// left, so no box crosses either edge. New: the web does this with CSS `min-width`.
    static func frame(_ box: UltraMapBox, pin: UltraMapPin, trackWidth: Double, minWidth: Double)
        -> (x: Double, width: Double) {
        let width = max(box.width * trackWidth, minWidth)
        switch pin {
        case .leading(let left): return (left * trackWidth, width)
        case .trailing(let inset): return (trackWidth - inset * trackWidth - width, width)
        }
    }

    /// The steps strictly between 0 and the end (both are drawn by the caller) (web `axisTicks`).
    static func axisTicks(length: Double) -> [Double] {
        var step: Double = length >= 7200 ? 3600 : length >= 1800 ? 900 : 300
        while step < minStep * length { step *= 2 }
        var ticks: [Double] = []
        var at = step
        while at < length {
            if (length - at) / length >= endGap { ticks.append(at) }
            at += step
        }
        return ticks
    }

    /// Lane height by topic count; numbers only where a digit fits (web `laneStyle`).
    static func laneStyle(topicCount: Int) -> UltraMapLaneStyle {
        if topicCount <= 8 { return UltraMapLaneStyle(height: 8, numbered: true) }
        if topicCount <= 16 { return UltraMapLaneStyle(height: 5, numbered: false) }
        return UltraMapLaneStyle(height: 3, numbered: false)
    }

    /// The palette slot, 1...6, of the topic at list index `index` (web `colourSlot`).
    static func colourSlot(index: Int) -> Int {
        index % 6 + 1
    }

    /// Seconds the spans cover inside `[0, length]`, summed, not merged, not capped (web `clippedSec`).
    static func clippedSeconds(_ spans: [UltraMapSpan], length: Double) -> Double {
        spans.reduce(0) { $0 + max(0, min($1.endSec, length) - max($1.startSec, 0)) }
    }

    /// Before the playhead heard, after it not; at or before the start nothing is heard, at or after the end
    /// all of it (web `splitAtPlayhead`).
    static func split(_ span: UltraMapSpan, at seconds: Double) -> [UltraMapPiece] {
        // `!(a > b)` rather than `a <= b`: a NaN position is nothing heard.
        if !(seconds > span.startSec) { return [UltraMapPiece(span: span, heard: false)] }
        if seconds >= span.endSec { return [UltraMapPiece(span: span, heard: true)] }
        return [UltraMapPiece(span: UltraMapSpan(startSec: span.startSec, endSec: seconds), heard: true),
                UltraMapPiece(span: UltraMapSpan(startSec: seconds, endSec: span.endSec), heard: false)]
    }

    /// Fractions of `length` for the chapter ticks: starts with `0 < start < length`, in the order given,
    /// duplicates kept. The caller passes the starts of the visible chapters only.
    static func tickFractions(chapterStarts: [Double], length: Double) -> [Double] {
        chapterStarts.filter { $0 > 0 && $0 < length }.map { $0 / length }
    }

    /// A playhead position as a fraction, clamped to `0...1`; NaN reads as 0.
    static func playhead(_ seconds: Double, length: Double) -> Double {
        guard length > 0, !seconds.isNaN else { return 0 }
        return min(1, max(0, seconds / length))
    }

    /// What the map says about itself, or nil when no map is drawn (no length, or nothing to draw for `rows`).
    static func summary(rows: UltraMapRows, topics: [[UltraMapSpan]], moments: [UltraMapSpan],
                        length: Double?) -> UltraMapSummary? {
        guard let length else { return nil }
        let showTopics = rows != .moments && !topics.isEmpty
        let showMoments = rows != .topics && !moments.isEmpty
        guard showTopics || showMoments else { return nil }
        return UltraMapSummary(
            showTopics: showTopics, showMoments: showMoments,
            topicCount: topics.count, momentCount: moments.count,
            topicSeconds: topics.reduce(0) { $0 + clippedSeconds($1, length: length) },
            momentSeconds: clippedSeconds(moments, length: length),
            length: length)
    }
}

extension UltraEpisodeMap {
    static let blockMinWidth = 2.0, stripMomentMinWidth = 4.0, laneInset = 16.0
    static let dimOpacity = 0.4, unheardOpacity = 0.45, playheadWidth = 2.0

    /// The wire parts as spans: `Double(startSec)`, `Double(endSec)`, in order.
    static func spans(_ parts: [UltraPart]) -> [UltraMapSpan] {
        parts.map { UltraMapSpan(startSec: Double($0.startSec), endSec: Double($0.endSec)) }
    }

    static func span(_ moment: UltraMoment) -> UltraMapSpan {
        UltraMapSpan(startSec: Double(moment.startSec), endSec: Double(moment.endSec))
    }

    /// The starts of the rows with `isHidden == false`, in order, duplicates kept. Its count is
    /// the label's chapter count.
    static func visibleChapterStarts(_ chapters: [Chapter]) -> [Double] {
        chapters.filter { !$0.isHidden }.map(\.startTime)
    }
}

// MARK: - Live state

/// The run player's state as plain values. Nil (from `mapRun`) when it is idle, failed, or has no run.
struct UltraMapRun: Equatable, Sendable {
    let clipId: String
    let origin: UltraRunOrigin
    let isJumping: Bool
    let partIndex: Int
    let parts: [UltraPart]
}

/// What the map lights while a run of this result's clips plays.
enum UltraMapLive: Equatable, Sendable {
    case rest
    case topic(index: Int, playheadSec: Double)      // index in the drawable topics
    case moment(index: Int, playheadSec: Double)     // index in the drawable moments
}

/// Imports Foundation only; it names `UltraRunPlayer.Status` and `UltraRunOrigin` from the same module.
extension UltraEpisodeMap {
    /// Nil for `.idle`, `.failed` or no run; `isJumping` is `status == .jumping`.
    static func mapRun(status: UltraRunPlayer.Status, origin: UltraRunOrigin, run: UltraRun?, partIndex: Int) -> UltraMapRun? {
        switch status {
        case .idle, .failed: return nil
        case .loading, .playing, .paused, .jumping: break
        }
        guard let run else { return nil }
        return UltraMapRun(clipId: run.clipId, origin: origin, isJumping: status == .jumping, partIndex: partIndex,
                           parts: run.parts)
    }

    /// `parts[partIndex - 1].endSec` while jumping with `partIndex > 0`, else `filePosition`
    /// clamped into `parts[partIndex]` (NaN reads as that part's start); nil when `partIndex` is outside `parts`.
    static func playheadSeconds(parts: [UltraPart], partIndex: Int, isJumping: Bool, filePosition: Double) -> Double? {
        guard parts.indices.contains(partIndex) else { return nil }
        if isJumping, partIndex > 0 { return Double(parts[partIndex - 1].endSec) }
        let part = parts[partIndex]
        let start = Double(part.startSec)
        // NaN reads as the part's start; a stale position (the listener's own episode while the run loads) clamps.
        return filePosition.isNaN ? start : min(max(filePosition, start), Double(part.endSec))
    }

    /// Which map row is lit, if any. Any origin other than `.screen` is `.rest`.
    static func live(rows: UltraMapRows, topicIds: [String], momentIds: [String], run: UltraMapRun?, filePosition: Double) -> UltraMapLive {
        // Up Next clips play through the same run player, but the map never lights for them.
        guard let run, run.origin == .screen,
              let playhead = playheadSeconds(parts: run.parts, partIndex: run.partIndex, isJumping: run.isJumping,
                                             filePosition: filePosition) else { return .rest }
        if rows != .moments, let index = topicIds.firstIndex(of: run.clipId) {
            return .topic(index: index, playheadSec: playhead)
        }
        if rows != .topics, let index = momentIds.firstIndex(of: run.clipId) {
            return .moment(index: index, playheadSec: playhead)
        }
        return .rest
    }
}

// MARK: - Why a map is not drawn

extension UltraEpisodeMap {
    /// Why the section draws nothing, as the log says it.
    enum NotDrawn: Equatable, Sendable { case noLength, nothingToDraw }

    /// What identifies one "not drawn" report: a reason, for one episode, on one tab. The log is written when this changes.
    struct NotDrawnKey: Equatable, Sendable {
        let reason: NotDrawn
        let guid: String
        let rows: UltraMapRows
    }

    /// The reason `summary(rows:topics:moments:length:)` would be nil, or nil when it would not be. The same rule, asked without building
    /// the spans: no length first, then nothing in the rows this tab shows.
    static func notDrawn(rows: UltraMapRows, hasTopics: Bool, hasMoments: Bool, length: Double?) -> NotDrawn? {
        guard length != nil else { return .noLength }
        let showsTopics = rows != .moments && hasTopics
        let showsMoments = rows != .topics && hasMoments
        return showsTopics || showsMoments ? nil : .nothingToDraw
    }
}

// MARK: - The episode strip

/// What the strip under an Up Next clip's time line draws: the clip's parts across the whole episode.
struct UltraStripModel: Equatable, Sendable {
    let kind: UltraRun.Kind
    /// The run's parts as played, unshifted (iOS has no nudge).
    let spans: [UltraMapSpan]
    let lengthSec: Double
    /// Where the playhead stands in the episode, in seconds.
    let positionSec: Double
    /// The clip's own length (`UltraRun.totalSec`). A `Double`, like every second the copy formats.
    let runSec: Double
}

extension UltraEpisodeMap {
    /// Nil for a `.screen` run (the strip's only web home is the Up Next clip bar), for a `partIndex` outside the run,
    /// or with no length. The length is the first of the loaded file's, the row's, then Ultra's measure (web `SegmentPlayerBar`). The
    /// spans are the run's parts, unshifted. The position is `playheadSeconds(parts:partIndex:isJumping:filePosition:)`, so a jump
    /// holds at the end of the part that ended.
    static func strip(origin: UltraRunOrigin, run: UltraRun, source: UltraRunSource?, partIndex: Int, isJumping: Bool,
                      loadedDuration: Double, filePosition: Double) -> UltraStripModel? {
        if case .screen = origin { return nil }
        guard let position = playheadSeconds(parts: run.parts, partIndex: partIndex, isJumping: isJumping, filePosition: filePosition),
              let length = firstLength([loadedDuration, source?.durationSeconds.map(Double.init),
                                        source?.measuredDurationSec.map(Double.init)]) else { return nil }
        return UltraStripModel(kind: run.kind, spans: spans(run.parts), lengthSec: length, positionSec: position,
                               runSec: Double(run.totalSec))
    }
}
