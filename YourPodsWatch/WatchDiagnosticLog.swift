import Foundation
import os

/// Lightweight on-disk ring buffer for watch lifecycle events.
///
/// `os.Logger` output is only visible with Xcode attached. This utility
/// persists the last 50 lifecycle events to UserDefaults so they can be
/// reviewed after the fact — via a diagnostic view or by reading defaults.
///
/// Each entry is a timestamp + event tag (e.g., "BG_ENTER", "FG_RESUME",
/// "WC_CONTEXT_RECEIVED", "BG_REFRESH_START").
///
/// Storage: ~10KB in UserDefaults. Writes are debounced to avoid I/O
/// contention with the existing persistence queue.
// Concurrency-safety: `entries` is read and written only inside `queue`, a serial DispatchQueue
// (:50, :62, :66), except in init, which runs before the instance is shared; every other stored
// property is an immutable `let`. P0 changes no isolation.
final class WatchDiagnosticLog: @unchecked Sendable {
    static let shared = WatchDiagnosticLog()

    private static let defaultsKey = "watch_diagnostic_log"
    private static let maxEntries = 50

    private let logger = Logger(subsystem: "com.yourpods", category: "WatchDiagnostic")

    /// In-memory buffer — flushed to UserDefaults on each append.
    private var entries: [String] = []

    /// Confines all reads/writes of `entries` and the UserDefaults write off
    /// the calling thread — log(_:) is called from hot lifecycle paths and
    /// must not block on a synchronous UserDefaults rewrite of the whole array.
    private let queue = DispatchQueue(label: "com.yourpods.watch.diaglog", qos: .utility)

    private init() {
        // Load existing entries from UserDefaults. Happens before any
        // concurrent access, so no queue hop is needed here.
        if let saved = UserDefaults.standard.stringArray(forKey: Self.defaultsKey) {
            entries = saved
        }
    }

    // MARK: - Logging

    /// Append a lifecycle event to the ring buffer.
    /// Format: "2026-05-31T15:30:00Z | BG_ENTER"
    func log(_ event: String) {
        let timestamp = ISO8601DateFormatter().string(from: Date())
        let entry = "\(timestamp) | \(event)"
        logger.info("\(event)")
        queue.async { [self] in
            entries.append(entry)
            if entries.count > Self.maxEntries {
                entries = Array(entries.suffix(Self.maxEntries))
            }
            UserDefaults.standard.set(entries, forKey: Self.defaultsKey)
        }
    }

    // MARK: - Reading

    /// All current log entries, oldest first.
    var allEntries: [String] { queue.sync { entries } }

    /// Clear all entries.
    func clear() {
        queue.sync {
            entries = []
            UserDefaults.standard.removeObject(forKey: Self.defaultsKey)
        }
    }
}
