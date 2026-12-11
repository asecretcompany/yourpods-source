import XCTest

/// Where tip code may and may not live (plan Global Constraints). TipKit is imported only under `Tips/`; the surfaces that
/// run with nobody looking at the phone (audio, the player state, the sleep timer, CarPlay, the watch, Siri, the Mac menu
/// bar, widgets) never touch tips; CarPlay reaches tips only through the app's one connection hook; the views that
/// re-render twice a second while audio plays host no tip state, only the rows that store a feed URL; and every tip gets its
/// gate rule and "Don't Show Tips" from the protocol.
final class TipsWiringGuardTests: XCTestCase {

    private static let app = "YourPods/YourPods"

    /// The app's Swift sources, path relative to `YourPods/YourPods/`, comments blanked (strings too unless `keepStrings`).
    private func appSources(keepStrings: Bool = false) throws -> [(path: String, text: String)] {
        try SourceScanning.swiftSources(under: [Self.app]).map { file in
            (file.path.components(separatedBy: "YourPods/YourPods/").last ?? file.path,
             String(SourceScanning.masked(file.text, keepStrings: keepStrings)))
        }
    }

    func test_importTipKit_onlyUnderTips() throws {
        let sources = try appSources()
        XCTAssertGreaterThan(sources.count, 100, "the scan is misrooted")
        let importers = sources.filter { $0.text.contains("import TipKit") }.map(\.path)
        XCTAssertFalse(importers.isEmpty, "premise: the tips import TipKit")
        XCTAssertEqual(importers.filter { !$0.hasPrefix("Tips/") }, [], "import TipKit only under Tips/")
    }

    private static let forbiddenInOffScreenSurfaces = ["TipsCenter", "TipEventStore", "Tips.", "sendDonation", ".donate(", "invalidate(reason:"]

    func test_offScreenSurfaces_neverTouchTips() throws {
        let files = ["Audio/AudioManager.swift", "State/PlayerManager.swift", "State/SleepTimerManager.swift",
                     "Services/CarPlayService.swift", "Services/WatchService.swift", "Mac/MacMenuBarLiveSource.swift"]
        let sources = try appSources()
        var scanned: [(path: String, text: String)] = sources.filter { files.contains($0.path) || $0.path.hasPrefix("Services/Intents/") }
        XCTAssertEqual(Set(scanned.map(\.path)).intersection(files).count, files.count, "a named surface moved: \(scanned.map(\.path))")
        XCTAssertGreaterThan(scanned.filter { $0.path.hasPrefix("Services/Intents/") }.count, 0, "premise: Services/Intents/")
        let widgets = try SourceScanning.swiftSources(under: ["YourPodsWidgets"]).map { ($0.path, String(SourceScanning.masked($0.text))) }
        XCTAssertGreaterThan(widgets.count, 0, "premise: YourPodsWidgets/")
        scanned += widgets
        var found: [String] = []
        for (path, text) in scanned {
            for word in Self.forbiddenInOffScreenSurfaces where text.contains(word) { found.append("\(path): \(word)") }
        }
        XCTAssertEqual(found, [])
    }

    func test_carPlayConnection_reachesTipsOnlyThroughTheAppHook() throws {
        let sources = try appSources()
        let app = try XCTUnwrap(sources.first { $0.path == "YourPodsApp.swift" })
        let lines = app.text.components(separatedBy: "\n").filter { $0.contains("TipsCenter.shared.setCarPlayConnected(") }
        XCTAssertEqual(lines.count, 1, "one hook")
        XCTAssertTrue(lines.first?.contains("CarPlayService.shared.connectionChanged =") == true, "on the CarPlay connection callback")
        let others = sources.filter { !$0.path.hasPrefix("Tips/") && $0.path != "YourPodsApp.swift" && $0.text.contains("setCarPlayConnected") }
        XCTAssertEqual(others.map(\.path), [])
    }

    /// Files whose views re-evaluate about twice a second while audio plays.
    private static let hotFiles = ["Views/PlayerView.swift", "Views/Components/NowPlayingBar.swift", "Views/EpisodeDetailSheet.swift",
                                   "Views/Components/ChapterListSheet.swift", "Views/Components/TranscriptListSheet.swift"]

    /// The tip names a hot file may contain: a count in a button's closure, and the views that store only a feed URL (each a
    /// separate struct whose body re-renders only when the show changes): the player's tip slot for tips 1 and 3, and tip 2's
    /// row. The speed sheets inside two of these files are separate structs and not hot.
    private static let allowedTipNames: Set<String> = ["TipsCenter.shared.record(", "PlayerTipRows(", "SpeedForEpisodeTipRow("]

    /// Every name containing `Tip` (an identifier, then a `(` or `.` if one follows), so a new tip type or call shows up.
    static func tipNames(in text: String) -> [String] {
        let pattern = /\b[A-Za-z0-9_]*Tip[A-Za-z0-9_]*(?:\.shared\.[a-zA-Z]+)?\(?/
        return text.matches(of: pattern).map { String($0.output) }
    }

    func test_tipNames_scannerFixtures() {
        XCTAssertEqual(Self.tipNames(in: "TipsCenter.shared.record(.x) PerShowSkipTipRow(podcastUrl: u) .macTooltip(\"a\")"),
                       ["TipsCenter.shared.record(", "PerShowSkipTipRow("])
        XCTAssertEqual(Self.tipNames(in: "YourPodsInlineTip(T()) .yourPodsPopoverTip(t) TipInputs.gateOpen"),
                       ["YourPodsInlineTip(", "yourPodsPopoverTip(", "TipInputs"])
    }

    func test_hotBodies_hostNoTipState() throws {
        let sources = try appSources()
        let hot = sources.filter { Self.hotFiles.contains($0.path) || $0.path.hasPrefix("Views/Ultra/") }
        XCTAssertEqual(Set(hot.map(\.path)).intersection(Self.hotFiles).count, Self.hotFiles.count, "a hot file moved")
        XCTAssertGreaterThan(hot.filter { $0.path.hasPrefix("Views/Ultra/") }.count, 10, "premise: Views/Ultra/")
        var found: [String] = []
        for (path, text) in hot {
            for word in ["popoverTip(", "TipView(", "shouldDisplay", "TipInputs.", "YourPodsInlineTip(", "yourPodsPopoverTip("]
            where text.contains(word) { found.append("\(path): \(word)") }
            for name in Self.tipNames(in: text) where !Self.allowedTipNames.contains(name) { found.append("\(path): \(name)") }
        }
        XCTAssertEqual(found, [])
    }

    func test_everyTipConformsThroughTheProtocol() throws {
        let tips = try appSources().filter { $0.path.hasPrefix("Tips/") }
        XCTAssertGreaterThanOrEqual(tips.count, 8, "premise: the Tips folder")
        var found: [String] = []
        for (path, text) in tips where path != "Tips/YourPodsTip.swift" {
            for word in ["var rules", "var actions"] where text.contains(word) { found.append("\(path): \(word)") }
        }
        XCTAssertEqual(found, [], "a tip writes tipRules / tipActions; the protocol adds the gate and Don't Show Tips")
    }
}
