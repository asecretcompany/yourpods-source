import XCTest
@testable import YourPods

/// The full player's Previous and Next while a run owns it (C4, web `SegmentPlayerBar` `prevLabel` / `nextLabel`): each button
/// is named for what it does there, and the sleep timer offers no End of Episode (DriftOff) while a moment or topic plays.
///
/// The labels are pure producers, `UltraRunPlayer.controls` is read through a small fake engine whose loads finish at once, and the
/// views are pinned by source scans (the views cannot be built in a test), as the other Ultra surfaces are.
@MainActor
final class UltraPlayerControlLabelTests: XCTestCase {

    // MARK: - Doubles

    /// `AudioManager` as the run sees it, with loads that finish at once.
    @MainActor
    private final class FakeEngine: PlaylistSegmentEngine {
        var isInSegmentSession = false
        var enginePosition: TimeInterval = 0
        var engineIsPlaying = false
        var engineIntendsPlayback: Bool { engineIsPlaying }
        var currentItemId: String? = "listener-episode"

        func beginSegmentSession() {
            isInSegmentSession = true
            engineIsPlaying = false
        }

        func loadSegment(_ item: QueueItem, autoPlay: Bool, keepingRate: Bool) async {
            currentItemId = item.id
            enginePosition = TimeInterval(item.positionSeconds)
            engineIsPlaying = autoPlay
        }

        func seekSegment(to seconds: TimeInterval) { enginePosition = seconds }
        func pauseSegment() { engineIsPlaying = false }
        func resumeSegment() { engineIsPlaying = true }

        func endSegmentSession() {
            isInSegmentSession = false
            engineIsPlaying = false
        }
    }

    @MainActor
    private final class FakeCue: UltraCuePlaying {
        func playCue() async {}
        func stopCue() {}
    }

    @MainActor
    private final class FakeAnnouncer: UltraJumpAnnouncing {
        func announce(_ text: String, limit: Duration) async {}
    }

    /// Counts every read of the settings, as the app's closure does (three `UserDefaults` reads each).
    @MainActor
    private final class Rig {
        let engine = FakeEngine()
        let cue = FakeCue()
        let announcer = FakeAnnouncer()
        var settings: UltraRunSettings
        private(set) var settingsReads = 0
        private(set) var player: UltraRunPlayer!

        init(nextLeavesTopic: Bool = false) {
            settings = UltraRunSettings(jumpNote: true, jumpSound: true, nextLeavesTopic: nextLeavesTopic)
            player = UltraRunPlayer(
                engine: engine, cue: cue, announcer: announcer,
                settings: { [unowned self] in
                    self.settingsReads += 1
                    return self.settings
                },
                resumeListener: {},
                currentItemId: { [unowned self] in self.engine.currentItemId },
                localFile: { _ in nil },
                account: { "listener@example.com" },
                onFinished: { _, _ in },
                sleep: { _ in })
        }
    }

    // MARK: - Fixtures

    private static let partOne = UltraPart(startSec: 754, endSec: 1201)
    private static let partTwo = UltraPart(startSec: 6020, endSec: 6262)

    private let source = UltraRunSource(
        episodeGuid: "ep-guid", podcastUrl: "https://feed.example.com/rss",
        audioUrl: "https://cdn.example.com/ep.mp3",
        episodeTitle: "The Episode", podcastTitle: "The Show", artworkUrl: nil,
        durationSeconds: 7200)

    private func topicRun() throws -> UltraRun {
        try XCTUnwrap(UltraRun(topic: UltraTopic(id: "ultra-topic:t1", title: "The whole topic", summary: nil,
                                                 parts: [Self.partOne, Self.partTwo], totalSec: nil, played: false)))
    }

    private func momentRun() throws -> UltraRun {
        try XCTUnwrap(UltraRun(moment: UltraMoment(id: "ultra-moment:m1", startSec: 100, endSec: 160,
                                                   title: "A moment", quote: nil)))
    }

    // MARK: - Waiting (polls the main actor; never sleeps)

    private func waitUntil(_ what: String, file: StaticString = #filePath, line: UInt = #line,
                           _ condition: () -> Bool) async {
        for _ in 0..<1_000 {
            if condition() { return }
            await Task.yield()
        }
        XCTFail("timed out waiting for \(what)", file: file, line: line)
    }

    /// A rig whose run plays its first part.
    private func playingRig(_ run: UltraRun, origin: UltraRunOrigin, nextLeavesTopic: Bool = false) async -> Rig {
        let rig = Rig(nextLeavesTopic: nextLeavesTopic)
        rig.player.play(run, source: source, origin: origin)
        await waitUntil("part 1 to play") { rig.player.status == .playing }
        return rig
    }

    /// The topic's second part playing, by scrubbing the joined time line into it.
    private func scrubIntoPartTwo(_ rig: Rig) async {
        rig.player.seek(toJoined: 460)   // part 1 is 447 s long
        await waitUntil("part 2 to play") { rig.player.partIndex == 1 && rig.player.status == .playing }
    }

    // MARK: - The labels

    func test_previousAndNextLabels_table() {
        let previous: [(UltraRun.Kind?, String)] = [
            (nil, "Restart Episode"),
            (.topic, "Play this part from the start"),
            (.moment, "Play this clip from the start"),
        ]
        for (kind, expected) in previous {
            XCTAssertEqual(UltraResultsCopy.previousControlLabel(kind), expected, "Previous for \(String(describing: kind))")
        }

        let next: [(String, UltraRunControls?, String)] = [
            ("no run", nil, "Next Episode"),
            ("topic, next to a part, from Up Next",
             UltraRunControls(kind: .topic, nextGoesToAPart: true, fromUpNext: true), "Next part"),
            ("topic, next to a part, from a screen",
             UltraRunControls(kind: .topic, nextGoesToAPart: true, fromUpNext: false), "Next part"),
            ("topic on its last part, from Up Next",
             UltraRunControls(kind: .topic, nextGoesToAPart: false, fromUpNext: true), "Next in Up Next"),
            ("topic on its last part, screen",
             UltraRunControls(kind: .topic, nextGoesToAPart: false, fromUpNext: false), "Stop Topic"),
            ("moment, Up Next",
             UltraRunControls(kind: .moment, nextGoesToAPart: false, fromUpNext: true), "Next in Up Next"),
            ("moment, screen",
             UltraRunControls(kind: .moment, nextGoesToAPart: false, fromUpNext: false), "Stop Moment"),
        ]
        for (name, controls, expected) in next {
            XCTAssertEqual(UltraResultsCopy.nextControlLabel(controls), expected, "Next for \(name)")
        }
    }

    // MARK: - What the run says Previous and Next do

    private struct ControlsRow {
        let name: String
        let makeRun: (UltraPlayerControlLabelTests) throws -> UltraRun
        let origin: UltraRunOrigin
        var nextLeavesTopic = false
        var scrubIntoPartTwo = false
        let expected: UltraRunControls
    }

    func test_controls_followThePartTheSettingAndTheOrigin_table() async throws {
        let rows: [ControlsRow] = [
            ControlsRow(name: "two-part topic from Up Next, on part 1", makeRun: { try $0.topicRun() }, origin: .upNext(rowId: "r1"),
                        expected: UltraRunControls(kind: .topic, nextGoesToAPart: true, fromUpNext: true)),
            ControlsRow(name: "the same, after a scrub into part 2", makeRun: { try $0.topicRun() }, origin: .upNext(rowId: "r1"),
                        scrubIntoPartTwo: true,
                        expected: UltraRunControls(kind: .topic, nextGoesToAPart: false, fromUpNext: true)),
            ControlsRow(name: "two-part topic on part 1 with Next set to leave the topic", makeRun: { try $0.topicRun() },
                        origin: .upNext(rowId: "r1"), nextLeavesTopic: true,
                        expected: UltraRunControls(kind: .topic, nextGoesToAPart: false, fromUpNext: true)),
            ControlsRow(name: "two-part topic from a screen, on part 1", makeRun: { try $0.topicRun() }, origin: .screen,
                        expected: UltraRunControls(kind: .topic, nextGoesToAPart: true, fromUpNext: false)),
            ControlsRow(name: "moment from a screen", makeRun: { try $0.momentRun() }, origin: .screen,
                        expected: UltraRunControls(kind: .moment, nextGoesToAPart: false, fromUpNext: false)),
            ControlsRow(name: "moment from Up Next", makeRun: { try $0.momentRun() }, origin: .upNext(rowId: "r2"),
                        expected: UltraRunControls(kind: .moment, nextGoesToAPart: false, fromUpNext: true)),
        ]
        for row in rows {
            let run = try row.makeRun(self)
            let rig = await playingRig(run, origin: row.origin, nextLeavesTopic: row.nextLeavesTopic)
            if row.scrubIntoPartTwo { await scrubIntoPartTwo(rig) }
            XCTAssertEqual(rig.player.controls, row.expected, row.name)
        }
    }

    func test_controls_isNil_whenNoRunIsLive() {
        XCTAssertNil(Rig().player.controls, "an idle player has no run controls")
    }

    func test_controls_readTheSettingsOnlyWhenNextCouldGoToAPart() async throws {
        // A moment has no part after it.
        let momentToPlay = try momentRun()
        let topic = try topicRun()
        let moment = await playingRig(momentToPlay, origin: .upNext(rowId: "r1"))
        var before = moment.settingsReads
        _ = moment.player.controls
        XCTAssertEqual(moment.settingsReads, before, "a moment's controls read no settings")

        // A topic on its last part has no part after it.
        let last = await playingRig(topic, origin: .upNext(rowId: "r1"))
        await scrubIntoPartTwo(last)
        before = last.settingsReads
        _ = last.player.controls
        XCTAssertEqual(last.settingsReads, before, "a topic's last part reads no settings")

        // A topic on its first part could go to a part: exactly one read, per read of `controls`.
        let first = await playingRig(topic, origin: .upNext(rowId: "r1"))
        before = first.settingsReads
        _ = first.player.controls
        XCTAssertEqual(first.settingsReads, before + 1, "a topic's first part reads the settings once")
    }

    // MARK: - The views

    private func fileText(_ path: String) throws -> [Character] {
        let url = SourceScanning.repoRoot().appendingPathComponent(path)
        let text = try XCTUnwrap(try? String(contentsOf: url, encoding: .utf8), "cannot read \(path)")
        return SourceScanning.masked(text, keepStrings: true)
    }

    /// The text with every space and newline taken out, so a needle matches however the line is wrapped.
    private func squeezed(_ text: [Character]) -> String {
        String(text.filter { !$0.isWhitespace })
    }

    func test_thePlayersPreviousAndNext_takeTheirNamesFromTheRun() throws {
        let path = "YourPods/YourPods/Views/PlayerView.swift"
        let text = try fileText(path)

        let readOnce = "let runControls = runOwnsPlayer ? ultraRun?.controls : nil"
        let reads = SourceScanning.indices(of: readOnce, in: text)
        XCTAssertEqual(reads.count, 1, "one `\(readOnce)` in \(path)")

        let signature = "private func playerControls(for item: QueueItem) -> some View {"
        let signatures = SourceScanning.indices(of: signature, in: text)
        XCTAssertEqual(signatures.count, 1, "one `\(signature)`")
        let firstLabel = SourceScanning.indices(of: "previousControlLabel(", in: text).first
        if let read = reads.first, let head = signatures.first, let label = firstLabel {
            XCTAssertLessThan(head, read, "the read sits inside playerControls(for:)")
            XCTAssertLessThan(read, label, "the read comes before the first label that uses it")
        } else {
            XCTFail("playerControls(for:), the single read and previousControlLabel( must all be in \(path)")
        }

        for needle in [
            ".accessibilityLabel(UltraResultsCopy.previousControlLabel(runControls?.kind))",
            ".macTooltip(UltraResultsCopy.previousControlLabel(runControls?.kind))",
            ".accessibilityLabel(UltraResultsCopy.nextControlLabel(runControls))",
            ".macTooltip(UltraResultsCopy.nextControlLabel(runControls))",
        ] {
            XCTAssertEqual(SourceScanning.indices(of: needle, in: text).count, 1, "one `\(needle)` in \(path)")
        }

        // One read of `controls` per body pass (Review Focus 7): never inside a modifier, which would evaluate it four times.
        XCTAssertEqual(SourceScanning.indices(of: "ultraRun?.controls", in: text).count, 1,
                       "`ultraRun?.controls` is read once in \(path)")

        for literal in ["\"Restart Episode\"", "\"Next Episode\""] {
            XCTAssertTrue(SourceScanning.indices(of: literal, in: text).isEmpty,
                          "\(literal) is the episode's wording: the player takes it from UltraResultsCopy")
        }
    }

    func test_theSleepTimer_offersNoEndOfEpisode_whileARunOwnsThePlayer() throws {
        // The sheet draws its DriftOff preset only when it is offered, and keeps the timed presets.
        let sheetPath = "YourPods/YourPods/Views/Components/SleepTimerSheet.swift"
        let sheet = try fileText(sheetPath)
        let presetView = SourceScanning.indices(of: "private var presetView: some View {", in: sheet)
        XCTAssertEqual(presetView.count, 1, "one presetView in \(sheetPath)")
        let gates = SourceScanning.indices(of: "if offersEndOfEpisode {", in: sheet)
        XCTAssertEqual(gates.count, 1, "the DriftOff preset sits behind one `if offersEndOfEpisode {`")
        let starts = SourceScanning.indices(of: "sleepTimer.startEndOfEpisode()", in: sheet)
        XCTAssertEqual(starts.count, 1, "one DriftOff start in \(sheetPath)")
        if let head = presetView.first, let gate = gates.first, let start = starts.first,
           let open = sheet[gate...].firstIndex(of: "{"), let close = SourceScanning.matching(sheet, open: open) {
            XCTAssertLessThan(head, gate, "the gate is in presetView")
            XCTAssertTrue(gate < start && start < close, "the DriftOff start is inside the gate")
            let presets = SourceScanning.indices(of: "ForEach(SleepTimerManager.presets", in: sheet)
            XCTAssertEqual(presets.count, 1, "the timed presets stay")
            XCTAssertTrue(presets.allSatisfy { $0 > close }, "the timed presets are outside the gate: a run takes only End of Episode away")
        } else {
            XCTFail("the gate, the presetView and the DriftOff start must all be in \(sheetPath)")
        }
        XCTAssertTrue(squeezed(sheet).contains("varoffersEndOfEpisode:Bool=true"),
                      "the sheet offers End of Episode unless told not to: `var offersEndOfEpisode: Bool = true`")

        let bar = squeezed(try fileText("YourPods/YourPods/Views/Components/NowPlayingBar.swift"))
        XCTAssertTrue(bar.contains("SleepTimerSheet(offersEndOfEpisode:!runOwnsPlayer)"),
                      "the Now Playing bar presents the sheet with `offersEndOfEpisode: !runOwnsPlayer`")

        let quick = squeezed(try fileText("YourPods/YourPods/Views/Home/QuickActionsSection.swift"))
        let gate = "SleepTimerSheet(offersEndOfEpisode:!UltraResultsLayout.ownsPlayer(status:playerManager.ultraRun?.status??.idle,"
            + "itemIsRunPart:playerManager.audioManager.currentItem?.isUltraRunPart==true))"
        XCTAssertTrue(quick.contains(gate), "Quick Actions presents the sheet the way PlaybackMenuCommand.state(of:) reads the run")

        let menu = try fileText("YourPods/YourPods/Mac/MacCommands.swift")
        let button = "Button(\"DriftOff Mode\") { sleepTimer.startEndOfEpisode() }"
        let buttons = SourceScanning.indices(of: button, in: menu)
        XCTAssertEqual(buttons.count, 1, "one `\(button)` in MacCommands.swift")
        if let at = buttons.first {
            let after = SourceScanning.skipSpaces(menu, at + button.count)
            let next = String(menu[after..<min(after + ".disabled(state.runOwnsPlayer)".count, menu.count)])
            XCTAssertEqual(next, ".disabled(state.runOwnsPlayer)", "the menu's DriftOff Mode is dimmed while a run owns the player")
        }
    }
}
