import XCTest
@testable import YourPods

/// Every manual skip moves by the loaded show's distance,
/// `AudioManager.skipIntervals`. A surface that reads the GLOBAL instead still compiles, still works for every show without
/// its own value, and is wrong only for the shows that have one, which is exactly how per-podcast speed shipped three display
/// reads pointed at a value nothing updated any more. This guard is the one test that sees a missed surface.
///
/// It counts, per file of the app's sources, the reads of the two global distances (`settings.` / `settingsManager.` /
/// `settingsManager?.` + `skipForwardSeconds` / `skipBackwardSeconds`) and of their `UserDefaults` keys, with comments masked
/// and strings kept (the keys are strings). The table is exact: a new reader anywhere fails, and so does a sanctioned reader
/// that grew a second read. Each row says why that file may read the global.
final class SkipDistanceReadersGuardTests: XCTestCase {

    private static let patterns = [
        "settings.skipForwardSeconds", "settings.skipBackwardSeconds",
        "settingsManager.skipForwardSeconds", "settingsManager.skipBackwardSeconds",
        "settingsManager?.skipForwardSeconds", "settingsManager?.skipBackwardSeconds",
        "\"skipForwardSeconds\"", "\"skipBackwardSeconds\"",
    ]

    /// The files allowed to read the global, and how many reads each holds.
    private static let sanctioned: [String: (count: Int, why: String)] = [
        "YourPods/YourPods/State/SettingsManager.swift": (4, "the two properties' UserDefaults reads and writes"),
        "YourPods/YourPods/Views/SettingsView.swift": (8, "the global pickers' bindings, and the remote-actions footer that names them"),
        "YourPods/YourPods/State/PlayerManager.swift": (4, "the global tier of the resolution: settingsResolver and the mid-episode tracking"),
        "YourPods/YourPods/Services/WatchService.swift": (4, "the two Watch context lines (key and global value each), which carry the global for standalone Watch playback (rule 4)"),
        "YourPods/YourPods/Audio/AudioManager.swift": (2, "the one-time seed of skipIntervals before anything plays"),
        "YourPods/YourPods/Models/PodcastSettings.swift": (2, "not the global: fromServerPayload's local `settings` is a PodcastSettings"),
    ]

    func test_noProductionSurface_readsTheGlobalSkipDistanceDirectly() throws {
        var found: [String: Int] = [:]
        for file in try SourceScanning.swiftSources(under: ["YourPods/YourPods"]) {
            let text = String(SourceScanning.masked(file.text, keepStrings: true))
            let count = Self.patterns.reduce(0) { $0 + text.components(separatedBy: $1).count - 1 }
            if count > 0 { found[file.path] = count }
        }
        let unexpected = found.filter { Self.sanctioned[$0.key] == nil }.keys.sorted()
        XCTAssertEqual(unexpected, [], """
            These files read the GLOBAL skip distance. Read `AudioManager.skipIntervals` (the loaded show's resolved pair) \
            instead, or, if the file genuinely needs the global, add it to `sanctioned` with the reason.
            """)
        for (path, row) in Self.sanctioned {
            XCTAssertEqual(found[path] ?? 0, row.count, "\(path): \(row.why)")
        }
    }

    /// A distance without a numbered SF Symbol (`goforward.20` does not exist) must fall back to the plain glyph, never an
    /// empty image: the player surfaces now take their glyph from `WatchSkipIntervals.symbolName(for:direction:)`.
    func test_symbolName_fallsBack_forADistanceWithoutANumberedGlyph() {
        let rows: [(Int, WatchSkipIntervals.Direction, String)] = [
            (30, .forward, "goforward.30"), (15, .backward, "gobackward.15"), (90, .forward, "goforward.90"),
            (20, .forward, "goforward"), (120, .backward, "gobackward"), (1, .forward, "goforward"), (300, .backward, "gobackward"),
        ]
        for (seconds, direction, expected) in rows {
            XCTAssertEqual(WatchSkipIntervals.symbolName(for: seconds, direction: direction), expected, "\(seconds)s")
        }
    }
}
