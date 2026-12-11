import Foundation
import os

/// Lightweight model for an Up Next queue item in the widget.
struct WidgetUpNextItem: Codable, Equatable {
    let title: String
    let podcastTitle: String
    let artworkPath: String?
}

/// Shared data store for widgets and Apple Watch complications.
///
/// Both the watch app, widget extensions, and the main app read/write through
/// this store using an App Group container so widgets and the complication can
/// access the latest playback and queue state.
struct ComplicationData: Codable {
    var nowPlayingTitle: String?
    var nowPlayingPodcast: String?
    var isPlaying: Bool
    var upNextTitle: String?
    var upNextPodcast: String?
    var queueCount: Int
    var lastUpdated: Date

    // Widget-specific fields. The watch complication doesn't render these —
    // see `meaningfullyDiffers`, which deliberately ignores them.
    var artworkPath: String?
    var positionSeconds: Int
    var durationSeconds: Int
    var upNextItems: [WidgetUpNextItem]

    static let empty = ComplicationData(
        nowPlayingTitle: nil,
        nowPlayingPodcast: nil,
        isPlaying: false,
        upNextTitle: nil,
        upNextPodcast: nil,
        queueCount: 0,
        lastUpdated: Date(),
        artworkPath: nil,
        positionSeconds: 0,
        durationSeconds: 0,
        upNextItems: []
    )

    /// Custom decoder with backward-compatible defaults for new fields.
    /// Existing watchOS complications won't have the new widget keys.
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        nowPlayingTitle = try c.decodeIfPresent(String.self, forKey: .nowPlayingTitle)
        nowPlayingPodcast = try c.decodeIfPresent(String.self, forKey: .nowPlayingPodcast)
        isPlaying = try c.decodeIfPresent(Bool.self, forKey: .isPlaying) ?? false
        upNextTitle = try c.decodeIfPresent(String.self, forKey: .upNextTitle)
        upNextPodcast = try c.decodeIfPresent(String.self, forKey: .upNextPodcast)
        queueCount = try c.decodeIfPresent(Int.self, forKey: .queueCount) ?? 0
        lastUpdated = try c.decodeIfPresent(Date.self, forKey: .lastUpdated) ?? Date()
        artworkPath = try c.decodeIfPresent(String.self, forKey: .artworkPath)
        positionSeconds = try c.decodeIfPresent(Int.self, forKey: .positionSeconds) ?? 0
        durationSeconds = try c.decodeIfPresent(Int.self, forKey: .durationSeconds) ?? 0
        upNextItems = try c.decodeIfPresent([WidgetUpNextItem].self, forKey: .upNextItems) ?? []
    }

    /// Memberwise init
    init(
        nowPlayingTitle: String?,
        nowPlayingPodcast: String?,
        isPlaying: Bool,
        upNextTitle: String?,
        upNextPodcast: String?,
        queueCount: Int,
        lastUpdated: Date,
        artworkPath: String? = nil,
        positionSeconds: Int = 0,
        durationSeconds: Int = 0,
        upNextItems: [WidgetUpNextItem] = []
    ) {
        self.nowPlayingTitle = nowPlayingTitle
        self.nowPlayingPodcast = nowPlayingPodcast
        self.isPlaying = isPlaying
        self.upNextTitle = upNextTitle
        self.upNextPodcast = upNextPodcast
        self.queueCount = queueCount
        self.lastUpdated = lastUpdated
        self.artworkPath = artworkPath
        self.positionSeconds = positionSeconds
        self.durationSeconds = durationSeconds
        self.upNextItems = upNextItems
    }

    /// Equality ignoring `lastUpdated`. The widget data is re-pushed in bursts
    /// during sync / scene transitions carrying a fresh `lastUpdated` stamp but
    /// otherwise identical state. Comparing on the material fields lets the store
    /// skip those redundant app-group writes (see `ComplicationDataStore.write`).
    func isMateriallyEqual(to other: ComplicationData) -> Bool {
        nowPlayingTitle == other.nowPlayingTitle &&
        nowPlayingPodcast == other.nowPlayingPodcast &&
        isPlaying == other.isPlaying &&
        upNextTitle == other.upNextTitle &&
        upNextPodcast == other.upNextPodcast &&
        queueCount == other.queueCount &&
        artworkPath == other.artworkPath &&
        positionSeconds == other.positionSeconds &&
        durationSeconds == other.durationSeconds &&
        upNextItems == other.upNextItems
    }

    /// True when a field the complication actually renders changed.
    /// lastUpdated alone must not burn the complication reload budget.
    ///
    /// Deliberately narrower than `isMateriallyEqual` (used by the Home Screen
    /// widget's write-dedup, which also tracks artwork/position/duration/
    /// upNextItems): the watch complication only ever renders now-playing +
    /// up-next title/podcast/play-state/queue-count, so ticking position every
    /// second must not count as "meaningful" here.
    func meaningfullyDiffers(from other: ComplicationData) -> Bool {
        nowPlayingTitle != other.nowPlayingTitle
            || nowPlayingPodcast != other.nowPlayingPodcast
            || isPlaying != other.isPlaying
            || upNextTitle != other.upNextTitle
            || upNextPodcast != other.upNextPodcast
            || queueCount != other.queueCount
    }
}

/// The listener's skip-forward / skip-back intervals, as the Home Screen widget and the Live Activity
/// show and apply them.
///
/// Stored apart from ``ComplicationData``: that struct is rebuilt and rewritten from the app on every
/// playback push, so a copy of the intervals inside it would be reset to the defaults by the next tick.
/// The app writes these only when the listener changes them (and once at launch).
struct WidgetSkipIntervals: Equatable {
    var forward: Int
    var backward: Int

    /// What the app uses until the listener changes it, and what a widget shows before the app has
    /// ever written (an older app build, a fresh install).
    static let `default` = WidgetSkipIntervals(forward: 30, backward: 15)

    enum Direction { case forward, backward }

    /// SF Symbols draws the circular skip arrow with these numbers only; any other interval gets the
    /// plain arrow, never a glyph that claims a different number.
    private static let numberedSymbols: Set<Int> = [5, 10, 15, 30, 45, 60, 75, 90]

    func seconds(_ direction: Direction) -> Int { direction == .forward ? forward : backward }

    func symbolName(_ direction: Direction) -> String {
        let base = direction == .forward ? "goforward" : "gobackward"
        let seconds = seconds(direction)
        return Self.numberedSymbols.contains(seconds) ? "\(base).\(seconds)" : base
    }
}

extension ComplicationDataStore {
    private static let skipForwardKey = "widget_skip_forward_seconds"
    private static let skipBackwardKey = "widget_skip_backward_seconds"

    /// The intervals the app last wrote, or the defaults for a missing, non-positive or absurd value.
    func readSkipIntervals() -> WidgetSkipIntervals {
        func value(_ key: String, fallback: Int) -> Int {
            guard let stored = defaults?.object(forKey: key) as? Int, (1...600).contains(stored) else { return fallback }
            return stored
        }
        return WidgetSkipIntervals(
            forward: value(Self.skipForwardKey, fallback: WidgetSkipIntervals.default.forward),
            backward: value(Self.skipBackwardKey, fallback: WidgetSkipIntervals.default.backward))
    }

    /// Persists the intervals. Returns `true` if anything was written: an unchanged pair is not
    /// written again, since every app-group write is a suspension-straddle risk (0xDEAD10CC).
    @discardableResult
    func writeSkipIntervals(_ intervals: WidgetSkipIntervals) -> Bool {
        guard readSkipIntervals() != intervals || defaults?.object(forKey: Self.skipForwardKey) == nil else { return false }
        defaults?.set(intervals.forward, forKey: Self.skipForwardKey)
        defaults?.set(intervals.backward, forKey: Self.skipBackwardKey)
        return true
    }
}

/// Reads and writes ``ComplicationData`` to shared `UserDefaults`.
///
/// The App Group identifier must match the one configured in both
/// targets' entitlements and the Apple Developer portal.
// Concurrency-safety: `defaults` is UserDefaults (documented thread-safe) and never reassigned;
// `lastWritten`, the only mutable state, lives behind `lastWrittenLock`. The watch app, the iOS
// app's Live Activity service and the widget intents call `write` from their own threads.
final class ComplicationDataStore: @unchecked Sendable {
    static let shared = ComplicationDataStore()

    /// Must match the App Group configured in the target entitlements.
    /// The watch app + complication share one group on the WATCH; the iOS app
    /// + its widgets share a different one on the PHONE (separate devices,
    /// separate containers — the ids only need to be consistent per platform).
    #if os(watchOS)
    static let appGroupId = "group.com.asecretcompany.yourpods.watch"
    #else
    static let appGroupId = "group.com.asecretcompany.yourpods"
    #endif

    private let defaults: UserDefaults?
    private let key = "complication_data"

    /// In-memory snapshot of the last state we persisted, used to drop redundant
    /// writes that differ only by `lastUpdated`. Every write to the app-group
    /// store is a suspension-straddle risk (0xDEAD10CC); the widget pipeline
    /// re-pushes identical state in bursts, so this collapses a burst to one write.
    /// The lock also makes check-then-write atomic, so two racing identical writes
    /// can't both persist.
    private let lastWrittenLock = OSAllocatedUnfairLock<ComplicationData?>(initialState: nil)

    private init() {
        defaults = UserDefaults(suiteName: Self.appGroupId)
    }

    #if DEBUG
    /// Test-only init for injecting custom UserDefaults.
    init(defaults: UserDefaults?) {
        self.defaults = defaults
    }
    #endif

    /// Write the latest complication state.
    ///
    /// Skips the app-group write when the state is materially unchanged from the
    /// last write (only `lastUpdated` differs) — a redundant write is pure
    /// suspension-straddle risk with no UI benefit.
    /// Returns `true` if the state was actually persisted, `false` if the write
    /// was skipped (materially unchanged, or encoding failed). Callers use this
    /// to count only real app-group writes (e.g. `WriteInstrumentation`).
    @discardableResult
    func write(_ data: ComplicationData) -> Bool {
        // withLockUnchecked: the body touches `defaults` (UserDefaults isn't Sendable,
        // but is thread-safe — see the type's Concurrency-safety note).
        lastWrittenLock.withLockUnchecked { lastWritten in
            if let lastWritten, lastWritten.isMateriallyEqual(to: data) { return false }
            guard let encoded = try? JSONEncoder().encode(data) else { return false }
            defaults?.set(encoded, forKey: key)
            lastWritten = data
            return true
        }
    }

    /// Read the current complication state, or `.empty` if none.
    func read() -> ComplicationData {
        guard let data = defaults?.data(forKey: key),
              let decoded = try? JSONDecoder().decode(ComplicationData.self, from: data) else {
            return .empty
        }
        return decoded
    }
}
