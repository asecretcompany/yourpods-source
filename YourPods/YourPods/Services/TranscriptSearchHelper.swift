import Foundation

/// Pure search logic for finding matches within a transcript.
/// Extracted from TranscriptListSheet for testability.
enum TranscriptSearchHelper {
    
    /// Minimum query length before transcript search fires.
    static let minimumQueryLength = 2
    
    /// Find indices of transcript items that contain the query string.
    ///
    /// - Parameters:
    ///   - query: The search string (must be ≥ `minimumQueryLength` characters).
    ///   - transcript: The transcript to search within.
    /// - Returns: Array of indices into `transcript.items` that match, in order.
    static func findMatches(query: String, in transcript: Transcript) -> [Int] {
        findMatches(query: query, in: transcript, isCancelled: { false }) ?? []
    }

    /// Cues examined between two cancellation checks.
    static let cancellationStride = 256

    /// How long typing pauses before the transcript is searched.
    static let debounce: Duration = .milliseconds(150)

    /// The same search, abandoned as soon as `isCancelled` reports true (checked every
    /// `cancellationStride` cues). `nil` means it was abandoned, so a superseded search publishes nothing.
    static func findMatches(query: String, in transcript: Transcript, isCancelled: () -> Bool) -> [Int]? {
        guard query.count >= minimumQueryLength else { return [] }

        var indices: [Int] = []
        for (index, item) in transcript.items.enumerated() {
            if index % cancellationStride == 0, isCancelled() { return nil }
            if item.text.localizedCaseInsensitiveContains(query) {
                indices.append(index)
            }
        }
        return indices
    }

    /// The search off the main actor, stopping when the calling task is cancelled. A locale-aware
    /// substring pass over a 20k-cue transcript is tens of milliseconds, which is a hitch per keystroke
    /// when it runs where the typing is.
    static func findMatchesOffMain(query: String, in transcript: Transcript) async -> [Int]? {
        let search = Task.detached(priority: .userInitiated) {
            findMatches(query: query, in: transcript, isCancelled: { Task.isCancelled })
        }
        return await withTaskCancellationHandler { await search.value } onCancel: { search.cancel() }
    }
    
    /// Next match index, wrapping around to 0.
    static func nextMatchIndex(current: Int, totalMatches: Int) -> Int {
        guard totalMatches > 0 else { return 0 }
        return (current + 1) % totalMatches
    }
    
    /// Previous match index, wrapping around to last.
    static func previousMatchIndex(current: Int, totalMatches: Int) -> Int {
        guard totalMatches > 0 else { return 0 }
        return (current - 1 + totalMatches) % totalMatches
    }
}

/// Indexed cue lookup shared by the free transcript reader and Mac captions.
enum TranscriptTimeline {
    /// Return the original index of the last valid cue containing this absolute position.
    static func currentIndex(in cues: [TranscriptCue], at position: TimeInterval) -> Int? {
        currentIndex(count: cues.count, at: position, start: { cues[$0].start }, duration: { cues[$0].duration })
    }

    /// Use the same boundary rules without copying or reordering the reader's items.
    static func currentIndex(in items: [TranscriptItem], at position: TimeInterval) -> Int? {
        currentIndex(count: items.count, at: position, start: { items[$0].start }, duration: { items[$0].duration })
    }

    /// Return the current cue under the shared half-open timeline rules.
    static func currentCue(in cues: [TranscriptCue], at position: TimeInterval) -> TranscriptCue? {
        currentIndex(in: cues, at: position).map { cues[$0] }
    }

    /// Reject invalid, indefinite or overflowed timing before any cue projection.
    static func hasValidTiming(start: TimeInterval, duration: TimeInterval) -> Bool {
        let end = start + duration
        return start.isFinite && start >= 0 && duration.isFinite && duration > 0 && end.isFinite && end > start
    }

    private static func currentIndex(count: Int, at position: TimeInterval,
                                     start: (Int) -> TimeInterval, duration: (Int) -> TimeInterval) -> Int? {
        guard position.isFinite, position >= 0 else { return nil }
        for index in (0..<count).reversed() {
            let cueStart = start(index)
            let cueDuration = duration(index)
            if hasValidTiming(start: cueStart, duration: cueDuration),
               cueStart <= position, position < cueStart + cueDuration { return index }
        }
        return nil
    }
}

/// A cue lookup built once per transcript revision, so a playback tick does not rescan the transcript.
///
/// `TranscriptTimeline.currentIndex` is a reverse linear scan that revalidates every cue it passes. The
/// free reader ran it on the main actor at every playback tick, and for a position near the start of a
/// 20k-50k cue transcript that visits nearly every cue. Its answer is the LAST valid cue containing the
/// position. When the valid cues are sorted by start and none overlaps the next, at most one cue can
/// contain a position, so a binary search over their starts gives the same answer. Anything else
/// (rolling captions that overlap, cues out of order) keeps the scan, now over copied values, so the answer
/// is never different from the reference, only sometimes found faster.
struct TranscriptTimelineIndex: Sendable {
    /// Start, end and original index of each cue with valid timing, in cue order.
    private let starts: [TimeInterval]
    private let ends: [TimeInterval]
    private let cueIndices: [Int]
    /// True when the valid cues are in start order and none overlaps the next.
    private let isOrderedAndDisjoint: Bool

    /// Reads each cue exactly once; lookups never read them again.
    init(count: Int, start: (Int) -> TimeInterval, duration: (Int) -> TimeInterval) {
        var starts: [TimeInterval] = []
        var ends: [TimeInterval] = []
        var cueIndices: [Int] = []
        var ordered = true
        for index in 0..<count {
            let cueStart = start(index)
            let cueDuration = duration(index)
            guard TranscriptTimeline.hasValidTiming(start: cueStart, duration: cueDuration) else { continue }
            if let previousEnd = ends.last, cueStart < previousEnd { ordered = false }
            starts.append(cueStart)
            ends.append(cueStart + cueDuration)
            cueIndices.append(index)
        }
        self.starts = starts
        self.ends = ends
        self.cueIndices = cueIndices
        isOrderedAndDisjoint = ordered
    }

    init(items: [TranscriptItem]) {
        self.init(count: items.count, start: { items[$0].start }, duration: { items[$0].duration })
    }

    /// The original index of the last valid cue containing `position`, under the same half-open rules
    /// as `TranscriptTimeline.currentIndex`. `examined` is called once per cue slot looked at (a test seam).
    func currentIndex(at position: TimeInterval, examined: (() -> Void)? = nil) -> Int? {
        guard position.isFinite, position >= 0, !starts.isEmpty else { return nil }
        if isOrderedAndDisjoint {
            // The last cue that starts at or before the position; only it can contain the position.
            var low = 0, high = starts.count
            while low < high {
                examined?()
                let mid = (low + high) / 2
                if starts[mid] <= position { low = mid + 1 } else { high = mid }
            }
            guard low > 0, position < ends[low - 1] else { return nil }
            return cueIndices[low - 1]
        }
        for slot in stride(from: starts.count - 1, through: 0, by: -1) {
            examined?()
            if starts[slot] <= position, position < ends[slot] { return cueIndices[slot] }
        }
        return nil
    }
}

/// The reader's current-cue lookup, rebuilt only when the transcript changes.
///
/// Held in `@State` by the sheet, not observed: filling it during `body` is a cache, not a state change.
/// A transcript is identified by its length and its first and last cue ids, which are fresh on every
/// parse, so a replaced transcript is never mistaken for the one before it.
@MainActor
final class TranscriptTimelineCache {
    private struct Key: Equatable {
        let count: Int
        let first: UUID?
        let last: UUID?
    }

    private var key: Key?
    private var index: TranscriptTimelineIndex?
    /// How many times an index was built (a test seam).
    private(set) var buildCount = 0

    func currentIndex(in items: [TranscriptItem], at position: TimeInterval) -> Int? {
        let wanted = Key(count: items.count, first: items.first?.id, last: items.last?.id)
        if key != wanted || index == nil {
            index = TranscriptTimelineIndex(items: items)
            key = wanted
            buildCount += 1
        }
        return index?.currentIndex(at: position)
    }
}
