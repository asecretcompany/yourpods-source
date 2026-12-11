import XCTest
@testable import YourPods

/// Where tips count the listener's actions. A donation sits in a control's action closure, next to what the control
/// does, and never in a body, a playback path or a VoiceOver/keyboard step (plan Global Constraints, hot bodies).
final class TipDonationSiteTests: XCTestCase {

    private static let skipButtonFiles = [
        "YourPods/YourPods/Views/PlayerView.swift",
        "YourPods/YourPods/Views/Components/NowPlayingBar.swift",
        "YourPods/YourPods/Views/EpisodeDetailSheet.swift",
    ]

    /// `path` (repo-relative) with comments blanked, and string literals too unless `keepStrings`.
    private func masked(_ path: String, keepStrings: Bool = false) throws -> [Character] {
        let url = SourceScanning.repoRoot().appendingPathComponent(path)
        return SourceScanning.masked(try String(contentsOf: url, encoding: .utf8), keepStrings: keepStrings)
    }

    // MARK: - Skip buttons (tip 1)

    func test_onScreenSkipButtons_recordTheSkipEvent() throws {
        let record = "record(.skipButtonTapped)"
        for path in Self.skipButtonFiles {
            let lines = String(try masked(path)).components(separatedBy: "\n")
            let hits = lines.indices.flatMap { index in
                Array(repeating: index, count: lines[index].components(separatedBy: record).count - 1)
            }
            XCTAssertEqual(hits.count, 2, "\(path): one \(record) per skip button, back and forward")
            var directions: Set<String> = []
            for hit in hits {
                // The seek this tap made: on the same line, or up to 3 lines before.
                let seek = lines[max(0, hit - 3)...hit].last { $0.contains("seekRelative(seconds:") }
                if let seek, seek.contains("skipBackwardSeconds") { directions.insert("back") }
                else if let seek, seek.contains("skipForwardSeconds") { directions.insert("forward") }
                else { XCTFail("\(path):\(hit + 1): \(record) does not follow a skip button's seekRelative(seconds:)") }
            }
            XCTAssertEqual(directions, ["back", "forward"], "\(path): both skip buttons record")
        }
    }

    func test_progressBarSteps_recordNothing() throws {
        // A VoiceOver swipe or a Mac arrow on the mini player's progress line also seeks by the skip distances, but it is
        // not a skip-button tap.
        let text = try masked("YourPods/YourPods/Views/Components/NowPlayingBar.swift")
        let decl = try XCTUnwrap(SourceScanning.indices(of: "func stepBar(", in: text).first, "stepBar moved or was renamed")
        let open = try XCTUnwrap(text[decl...].firstIndex(of: "{"))
        let close = try XCTUnwrap(SourceScanning.matching(text, open: open))
        let body = String(text[open...close])
        XCTAssertTrue(body.contains("seekRelative("), "premise: stepBar seeks")
        XCTAssertFalse(body.contains("record("), "stepBar must not count toward a tip")
    }

    // MARK: - Tip 1 is an inline row under the player's controls

    func test_perShowSkipTip_isAnInlineRowUnderThePlayerControls() throws {
        // A popover over skip-forward covered the scrubber and swallowed the first tap on Play:
        // tip 1 is an inline row below the speed row, and nothing presents it as a popover.
        let player = String(try masked("YourPods/YourPods/Views/PlayerView.swift"))
        let row = "PlayerTipRows(podcastUrl: item.podcastUrl)"
        XCTAssertEqual(player.components(separatedBy: row).count - 1, 1, "PlayerView hosts the tip slot once")
        let lastBottomAction = try XCTUnwrap(player.range(of: "showAddNote = true"), "premise: the bottom row's last button")
        let rowAt = try XCTUnwrap(player.range(of: row))
        XCTAssertLessThan(lastBottomAction.lowerBound, rowAt.lowerBound, "the row comes after the speed / add-note row")
        XCTAssertFalse(player.contains("PerShowSkipTipAnchor"), "no popover anchor behind skip-forward")
        let tip = String(try masked("YourPods/YourPods/Tips/PerShowSkipTip.swift"))
        XCTAssertTrue(tip.contains("YourPodsInlineTip(PerShowSkipTip()"), "drawn by the shared inline wrapper")
        XCTAssertFalse(tip.contains("PopoverTip"), "not a popover")
    }

    // MARK: - Speed sheets (tip 2)

    /// The two speed pickers, and how to find the grid the row sits under: the full player's grid is a property (`speedGrid`, so
    /// the grid ends at its reference), the mini player's is drawn in the body (a `LazyVGrid(...) { ... }` block, so it ends at
    /// the block's closing brace).
    private static let speedSheets: [(path: String, type: String, gridMarker: String)] = [
        ("YourPods/YourPods/Views/PlayerView.swift", "SpeedPickerView", "speedGrid"),
        ("YourPods/YourPods/Views/Components/NowPlayingBar.swift", "SpeedPickerSheet", "LazyVGrid("),
    ]

    /// The declaration of `struct type` in `path`, comments blanked and strings kept.
    private func structSource(_ type: String, in path: String) throws -> String {
        let text = try masked(path, keepStrings: true)
        let decl = try XCTUnwrap(SourceScanning.indices(of: "struct \(type)", in: text).first, "\(type) moved or was renamed")
        let open = try XCTUnwrap(text[decl...].firstIndex(of: "{"))
        let close = try XCTUnwrap(SourceScanning.matching(text, open: open))
        return String(text[decl...close])
    }

    /// The index just past the speed grid in `sheet`: past the `speedGrid` reference, or past the closing brace of an inline
    /// `LazyVGrid(...) { ... }` block.
    private func gridEnd(in sheet: [Character], marker: String) throws -> Int {
        let start = try XCTUnwrap(SourceScanning.indices(of: marker, in: sheet).first, "the grid (\(marker)) moved or was renamed")
        guard marker.hasSuffix("(") else { return start + marker.count }
        let open = try XCTUnwrap(sheet[start...].firstIndex(of: "{"), "the grid's closure")
        return try XCTUnwrap(SourceScanning.matching(sheet, open: open), "the grid's closing brace") + 1
    }

    func test_speedSheets_recordSpeedPicks_andHostTheRow() throws {
        let record = "TipsCenter.shared.record(.speedPicked)"
        // `loadedPodcastUrl`, not `currentItem?.podcastUrl`: the ~5 s progress timer rewrites `currentItem`, and the sheet's
        // body would re-run with it.
        let row = "SpeedForEpisodeTipRow(podcastUrl: playerManager.audioManager.loadedPodcastUrl)"
        for (path, type, gridMarker) in Self.speedSheets {
            let sheet = try structSource(type, in: path)
            // The count is recorded in the grid button's closure, after the rate is set, and nowhere else in the sheet.
            let set = try XCTUnwrap(sheet.range(of: "playerManager.setPlaybackRate(Float(speed))"), "\(type): the grid button")
            let label = try XCTUnwrap(sheet[set.upperBound...].range(of: "} label:"), "\(type): the grid button's label")
            XCTAssertEqual(sheet[set.upperBound..<label.lowerBound].components(separatedBy: record).count - 1, 1,
                           "\(type): \(record) belongs in the grid button's closure, after setPlaybackRate")
            XCTAssertEqual(sheet.components(separatedBy: "record(").count - 1, 1, "\(type): one record call, in the grid button")
            // The row sits directly under the grid, once, and is handed the playing show's feed URL. Under it, not above: a row
            // that grows in above the grid moves every speed 232 pt under the finger that just picked one.
            XCTAssertEqual(sheet.components(separatedBy: "SpeedForEpisodeTipRow(").count - 1, 1, "\(type) hosts the row once")
            let chars = Array(sheet)
            let title = try XCTUnwrap(SourceScanning.indices(of: "Text(\"Playback Speed\")", in: chars).first, "\(type): the title")
            let at = try XCTUnwrap(SourceScanning.indices(of: row, in: chars).first, "\(type) passes the playing show's feed URL: \(row)")
            let gridEnd = try gridEnd(in: chars, marker: gridMarker)
            XCTAssertLessThan(title, gridEnd, "\(type): the grid comes after the title")
            XCTAssertLessThan(gridEnd, at, "\(type): the row comes after the grid")
        }
    }

    func test_speedPicks_areRecordedOnlyByTheTwoGridButtons() throws {
        // Not CarPlay's rate stepper, Siri, the Mac menu command, a remote command or PlayerManager: only a tap on a speed in
        // one of the two sheets counts toward the tip about those sheets.
        var sites: [String: Int] = [:]
        for (path, text) in try SourceScanning.swiftSources(under: ["YourPods/YourPods"]) {
            let count = String(SourceScanning.masked(text)).components(separatedBy: "record(.speedPicked)").count - 1
            if count > 0 { sites[path.components(separatedBy: "YourPods/YourPods/").last ?? path] = count }
        }
        XCTAssertEqual(sites, ["Views/PlayerView.swift": 1, "Views/Components/NowPlayingBar.swift": 1])
    }

    func test_speedTip_isAnInlineRow_thatRecordsNoDayItself() throws {
        let tip = String(try masked("YourPods/YourPods/Tips/SpeedForEpisodeTip.swift"))
        XCTAssertTrue(tip.contains("YourPodsInlineTip(SpeedForEpisodeTip()"), "drawn by the shared inline wrapper")
        XCTAssertTrue(tip.contains("PlayingShowSettingsTipHost(podcastUrl: podcastUrl)"), "hosted like tip 1: seeding, route and sheet")
        XCTAssertFalse(tip.contains("PopoverTip"), "not a popover")
        // The shared wrapper is the only place a day is recorded (appeared + drawn + at least half visible).
        for word in ["TipShowingRecorder", "tipBecameVisible", "setAppeared", "setDrawn", "setVisible", "setDisplayable"] {
            XCTAssertFalse(tip.contains(word), "the tip must not record a day itself: \(word)")
        }
    }

    func test_speedTipRow_storesOnlyThePodcastURL() throws {
        let path = "YourPods/YourPods/Tips/SpeedForEpisodeTip.swift"
        let text = try masked(path)
        XCTAssertEqual(Self.storedProperties(of: "SpeedForEpisodeTipRow", in: text), ["let podcastUrl: String?"])
        let source = String(text)
        for word in ["currentPosition", "currentDuration", "playbackRate"] {
            XCTAssertFalse(source.contains(word), "\(path) reads \(word)")
        }
    }

    // MARK: - Sound options (tip 3)

    private static let nowPlayingBar = "YourPods/YourPods/Views/Components/NowPlayingBar.swift"
    private static let playerView = "YourPods/YourPods/Views/PlayerView.swift"

    /// The braces-and-all body of the first declaration that starts with `declaration` in `text`.
    private func body(of declaration: String, in text: [Character]) throws -> String {
        let decl = try XCTUnwrap(SourceScanning.indices(of: declaration, in: text).first, "\(declaration) moved or was renamed")
        let open = try XCTUnwrap(text[decl...].firstIndex(of: "{"))
        let close = try XCTUnwrap(SourceScanning.matching(text, open: open))
        return String(text[open...close])
    }

    func test_overflowMenuToggles_recordTheSoundOptionEvent() throws {
        // Trim Silence and Volume Boost in the mini player's "…" menu: one record in each button's closure, after the toggle.
        let menu = try body(of: "var overflowMenu", in: try masked(Self.nowPlayingBar))
        let record = "TipsCenter.shared.record(.soundOptionToggled)"
        for toggle in ["skipSilenceEnabled.toggle()", "volumeBoostEnabled.toggle()"] {
            let at = try XCTUnwrap(menu.range(of: toggle), "premise: the menu toggles with \(toggle)")
            let label = try XCTUnwrap(menu[at.upperBound...].range(of: "} label:"), "\(toggle): the button's label")
            XCTAssertEqual(menu[at.upperBound..<label.lowerBound].components(separatedBy: record).count - 1, 1,
                           "\(record) belongs in the closure of the button that does \(toggle), after it")
        }
        XCTAssertEqual(menu.components(separatedBy: "record(").count - 1, 2, "one record call per toggle, nothing else in the menu")
    }

    func test_soundOptionToggles_areRecordedOnlyByTheTwoOverflowMenuButtons() throws {
        // Not CarPlay's volume-boost button, the Settings switches, Siri or a remote command: only a toggle in the mini
        // player's menu counts toward the tip about it.
        var sites: [String: Int] = [:]
        for (path, text) in try SourceScanning.swiftSources(under: ["YourPods/YourPods"]) {
            let count = String(SourceScanning.masked(text)).components(separatedBy: "record(.soundOptionToggled)").count - 1
            if count > 0 { sites[path.components(separatedBy: "YourPods/YourPods/").last ?? path] = count }
        }
        XCTAssertEqual(sites, ["Views/Components/NowPlayingBar.swift": 2])
    }

    func test_soundOptionsTip_isAnInlineRowAfterTheSkipRowInThePlayerControls() throws {
        // A popover on the mini player's "…" button swallowed the first press outside it (Play): the tip is an inline row in
        // the full player's tip slot, right after tip 1's row, and the mini player hosts no tip view for it.
        let player = try masked(Self.playerView)
        let controls = try body(of: "func playerControls(for item: QueueItem)", in: player)
        XCTAssertTrue(controls.contains("PlayerTipRows(podcastUrl: item.podcastUrl)"), "playerControls hosts the tip slot")
        XCTAssertFalse(String(player).contains("SoundOptionsTipRow(") || String(player).contains("PerShowSkipTipRow("),
                       "the two rows are built inside PlayerTipRows, not in the 2 Hz player body")
        XCTAssertFalse(String(player).contains("SoundOptionsTipAnchor"), "no popover anchor")
        XCTAssertFalse(String(try masked(Self.nowPlayingBar)).contains("SoundOptionsTip"), "the mini player hosts no tip view for tip 3")
        let tip = String(try masked("YourPods/YourPods/Tips/SoundOptionsTip.swift"))
        XCTAssertTrue(tip.contains("YourPodsInlineTip(SoundOptionsTip()"), "drawn by the shared inline wrapper")
        XCTAssertTrue(tip.contains("PlayingShowSettingsTipHost(podcastUrl: podcastUrl)"), "hosted like tips 1 and 2: seeding, route and sheet")
        XCTAssertFalse(tip.contains("PopoverTip"), "not a popover")
    }

    /// Tips 1 and 3 share the player's tip slot. Tip 3's row is added only once tip 1 is known not to take the slot, so the
    /// two never both draw and then one vanish. Known means decided by `PlayerTipSlot` from a state the
    /// slot builds itself, after it has written the followed flag for this show: TipKit's own first answer read a stale
    /// false at the first player open of a launch, and tip 3's row mounted (the decision's table is in `TipsCoreTests`).
    func test_playerTipRows_addTip3OnlyWhenTip1LeavesTheSlot() throws {
        let tips = String(try masked("YourPods/YourPods/Tips/SoundOptionsTip.swift")).filter { !$0.isWhitespace }
        let start = try XCTUnwrap(tips.range(of: "structPlayerTipRows:View{"), "PlayerTipRows moved or was renamed")
        let rows = tips[start.upperBound...]
        let skip = try XCTUnwrap(rows.range(of: "PerShowSkipTipRow(podcastUrl:podcastUrl)"), "tip 1's row")
        let slot = try XCTUnwrap(rows.range(of: "ifTipSlot.secondMayShow(firstDisplayable:PlayerTipSlot.skipTipTakesTheSlot(skipTip,current:key),firstHeldBack:TipsCenter.shared.isHeldBack(tipID:PerShowSkipTip().id,now:.now)){SoundOptionsTipRow(podcastUrl:podcastUrl)}"),
                                 "tip 3's row only while tip 1 leaves the slot")
        XCTAssertLessThan(skip.lowerBound, slot.lowerBound, "tip 1 first")
        XCTAssertFalse(rows.contains("tipDisplayable(PerShowSkipTip()"), "not TipKit's first answer alone: it reads a stale false")
        // The slot's key: the show, whether it is followed, and whether tips are live. Each makes TipKit lag, so each re-seeds.
        XCTAssertTrue(rows.contains("PlayerTipSlotKey(show:podcastUrl,followed:PodcastSettingsRoute.followedPodcast(feedURL:podcastUrl,in:podcastManager.subscriptions)!=nil,tipsLive:TipsCenter.shared.live.isOpen)"),
                      "the key reads the followed state and whether tips are live")
        // The slot's own task, keyed by that: it writes the followed flag, then seeds the verdict, then follows TipKit.
        let task = try XCTUnwrap(rows.range(of: ".task(id:key){awaitfollowTip1(key)}"), "the slot seeds again when its key changes")
        let write = try XCTUnwrap(rows.range(of: "TipsCenter.shared.setPlayingShowFollowed(key.followed)"), "the slot writes the flag itself")
        let seed = try XCTUnwrap(rows.range(of: "skipTip=SkipTipSlotState(key:key,"), "then seeds a fresh state for this key")
        let follow = try XCTUnwrap(rows.range(of: "forawaitshowninPerShowSkipTip().shouldDisplayUpdates"), "then follows TipKit")
        XCTAssertLessThan(write.lowerBound, seed.lowerBound, "the flag is written before the state is seeded")
        XCTAssertLessThan(seed.lowerBound, follow.lowerBound)
        XCTAssertTrue(rows.contains("skipTip?.tipKitSaid(shown,verdict:"), "each TipKit answer is folded in with a fresh verdict")
        XCTAssertFalse(rows.contains("skipTip?.verdict="), "a follow change re-seeds; patching the verdict kept TipKit's old answer")
        XCTAssertLessThan(task.lowerBound, write.lowerBound, "the write runs in that task")
    }

    func test_playerTipRows_storesOnlyThePodcastURL_andTip1sState() throws {
        let path = "YourPods/YourPods/Tips/SoundOptionsTip.swift"
        XCTAssertEqual(Self.storedProperties(of: "PlayerTipRows", in: try masked(path)),
                       ["let podcastUrl: String?", "@Environment(PodcastManager.self) private var podcastManager",
                        "@State private var skipTip: SkipTipSlotState?"])
        let source = String(try masked(path))
        for word in ["currentPosition", "currentDuration", "playbackRate", "UserDefaults", "settingsManager"] {
            XCTAssertFalse(source.contains(word), "\(path) reads \(word)")
        }
    }

    func test_soundOptionsTip_recordsNoDayItself() throws {
        // The shared inline wrapper is the only place a day is recorded (appeared + drawn + at least half visible).
        let tip = String(try masked("YourPods/YourPods/Tips/SoundOptionsTip.swift"))
        for word in ["TipShowingRecorder", "tipBecameVisible", "setAppeared", "setDrawn", "setVisible", "setDisplayable"] {
            XCTAssertFalse(tip.contains(word), "the tip must not record a day itself: \(word)")
        }
    }

    func test_soundOptionsTipRow_storesOnlyThePodcastURL() throws {
        let path = "YourPods/YourPods/Tips/SoundOptionsTip.swift"
        let text = try masked(path)
        XCTAssertEqual(Self.storedProperties(of: "SoundOptionsTipRow", in: text), ["let podcastUrl: String?"])
        let source = String(text)
        for word in ["currentPosition", "currentDuration", "playbackRate"] {
            XCTAssertFalse(source.contains(word), "\(path) reads \(word)")
        }
    }

    // MARK: - Sleep timer sheet (tip 4)

    private static let sleepTimerSheet = "YourPods/YourPods/Views/Components/SleepTimerSheet.swift"

    /// The number of `record(` calls in `path` per app file, keyed by the path under `YourPods/YourPods/`.
    private func recordSites(of call: String) throws -> [String: Int] {
        var sites: [String: Int] = [:]
        for (path, text) in try SourceScanning.swiftSources(under: ["YourPods/YourPods"]) {
            let count = String(SourceScanning.masked(text)).components(separatedBy: call).count - 1
            if count > 0 { sites[path.components(separatedBy: "YourPods/YourPods/").last ?? path] = count }
        }
        return sites
    }

    func test_sleepTimerSheet_recordsEveryStart_beforeItCloses() throws {
        let presets = try body(of: "private var presetView", in: try masked(Self.sleepTimerSheet))
        let record = "TipsCenter.shared.record(.sleepTimerStartedFromSheet)"
        for start in ["sleepTimer.startEndOfEpisode()", "sleepTimer.start(minutes: minutes)", "sleepTimer.start(minutes: customMinutes)"] {
            let at = try XCTUnwrap(presets.range(of: start), "premise: the sheet starts a timer with \(start)")
            let close = try XCTUnwrap(presets[at.upperBound...].range(of: "dismiss()"), "\(start): the sheet closes after it")
            XCTAssertEqual(presets[at.upperBound..<close.lowerBound].components(separatedBy: record).count - 1, 1,
                           "\(record) belongs between \(start) and the dismiss() that closes the sheet")
        }
        XCTAssertEqual(try recordSites(of: "record(.sleepTimerStartedFromSheet)"), ["Views/Components/SleepTimerSheet.swift": 3],
                       "only a start from the sheet counts: not Siri, CarPlay, the automatic timer or the Mac menu")
    }

    func test_sleepTimerSheet_hostsTheRowAboveTheAutomaticLink() throws {
        let sheet = Array(try structSource("SleepTimerSheet", in: Self.sleepTimerSheet))
        let body = try body(of: "var body: some View", in: sheet)
        XCTAssertEqual(body.components(separatedBy: "AutomaticSleepTimerTipRow()").count - 1, 1, "the sheet hosts the row once")
        let row = try XCTUnwrap(body.range(of: "AutomaticSleepTimerTipRow()"))
        let link = try XCTUnwrap(body.range(of: "NavigationLink"), "premise: the Automatic Sleep Timer link")
        XCTAssertLessThan(row.lowerBound, link.lowerBound, "the row sits above the link it is about")
        // On the Mac the sheet gets only the sleep timer and the settings: the row may read no @Observable environment.
        let tip = String(try masked("YourPods/YourPods/Tips/AutomaticSleepTimerTip.swift"))
        XCTAssertTrue(tip.contains("YourPodsInlineTip(AutomaticSleepTimerTip())"), "drawn by the shared inline wrapper")
        XCTAssertFalse(tip.contains("@Environment"), "the row reads no environment")
    }

    func test_automaticSleepTimer_isRetiredByTheSetting_notByTheTimer() throws {
        let content = String(try masked("YourPods/YourPods/Views/ContentView.swift"))
        let watch = content.components(separatedBy: "\n").filter { $0.contains(".onChange(of: settingsManager.sleepTimerAutoEnabled)") }
        XCTAssertEqual(watch.count, 1, "ContentView watches the setting once")
        XCTAssertTrue(watch.first?.contains("applyAutomaticSleepTimer(isOn:") == true, "and retires the tip from there")
        XCTAssertFalse(String(try masked("YourPods/YourPods/State/SleepTimerManager.swift")).contains("TipsCenter"),
                       "the sleep timer itself never reaches tips")
    }

    // MARK: - Show page (tip 5)

    private static let podcastDetail = "YourPods/YourPods/Views/PodcastDetailView.swift"

    func test_showPage_recordsAVisit_inATaskKeyedByTheShow() throws {
        let text = try masked(Self.podcastDetail)
        let task = try XCTUnwrap(SourceScanning.indices(of: ".task(id: podcast.url)", in: text).first,
                                 "PodcastDetailView records a visit in a .task(id: podcast.url)")
        let open = try XCTUnwrap(text[task...].firstIndex(of: "{"))
        let close = try XCTUnwrap(SourceScanning.matching(text, open: open))
        XCTAssertTrue(String(text[open...close]).contains("TipsCenter.shared.record(.showPageVisited)"))
        XCTAssertEqual(try recordSites(of: "record(.showPageVisited)"), ["Views/PodcastDetailView.swift": 1])
    }

    func test_showPage_placesTip5ByWhetherTheToolbarCanCollapse() throws {
        let compact = String(try masked(Self.podcastDetail)).filter { !$0.isWhitespace }
        XCTAssertTrue(compact.contains("lettipPlacement=TipPlacement.forCollapsibleToolbarItem(toolbarCanCollapse:TipPlacement.toolbarCanCollapse)"),
                      "placement is worked out once per body")
        XCTAssertTrue(compact.contains("letopenSettings=$showSettings"), "both arms open the gear's own sheet")
        // Popover arm: on the gear, only when placement is .popover.
        XCTAssertEqual(compact.components(separatedBy: ".podcastSettingsTipPopover").count - 1, 1, "one popover")
        XCTAssertTrue(compact.contains("iftipPlacement==.popover{settingsGearButton.podcastSettingsTipPopover{openSettings.wrappedValue=true}}else{settingsGearButton}"),
                      "the gear carries the popover only when placement is .popover")
        let gear = try body(of: "private var settingsGearButton", in: try masked(Self.podcastDetail, keepStrings: true))
        XCTAssertTrue(gear.contains("showSettings = true") && gear.contains("\"gearshape\""), "premise: the gear opens the settings sheet")
        // Inline arm: the list's first row, only when placement is .inline.
        XCTAssertEqual(compact.components(separatedBy: "PodcastSettingsTipRow{").count - 1, 1, "one row")
        let list = try XCTUnwrap(compact.range(of: "List{"))
        let row = try XCTUnwrap(compact.range(of: "iftipPlacement==.inline&&settingsTipDisplayable&&!PodcastSettingsTipRow.isHeldBack{PodcastSettingsTipRow{openSettings.wrappedValue=true}"),
                                "the row is there only when placement is .inline, and only while TipKit allows the tip and it is not held back")
        XCTAssertTrue(compact.contains(".podcastSettingsTipDisplayable($settingsTipDisplayable)"),
                      "an empty List row still draws a blank cell, so the page tracks whether the tip may show")
        let header = try XCTUnwrap(compact[list.upperBound...].range(of: "Section{"), "premise: the header section")
        XCTAssertLessThan(list.lowerBound, row.lowerBound)
        XCTAssertLessThan(row.lowerBound, header.lowerBound, "the row is the list's first row")
    }

    // MARK: - Library (tip 6)

    func test_notificationsTip_runsTheSameChoiceAsTheSettingsSwitch() throws {
        let settings = String(try masked("YourPods/YourPods/Views/SettingsView.swift", keepStrings: true))
        XCTAssertFalse(settings.contains("How would you like to receive notifications?"), "the dialog lives in one place now")
        XCTAssertEqual(settings.components(separatedBy: ".notificationModePrompt(isPresented: $showNotificationModePrompt)").count - 1, 1)
        let tip = String(try masked("YourPods/YourPods/Tips/NotificationsTip.swift"))
        XCTAssertEqual(tip.components(separatedBy: ".notificationModePrompt(isPresented:").count - 1, 1)
        let prompt = String(try masked("YourPods/YourPods/Views/Components/NotificationModePrompt.swift", keepStrings: true))
        for part in ["\"How would you like to receive notifications?\"", "Button(\"All Podcasts\")", "enableNotificationsForAllPodcasts()",
                     "Button(\"Let Me Choose\")", "requestPermissionIfNeeded()", "settings.newEpisodeNotificationsEnabled = false"] {
            XCTAssertTrue(prompt.contains(part), "the shared dialog keeps \(part)")
        }
    }

    func test_notificationsTipRow_sitsUnderTheFilterBar_andWorksOutItsOwnEligibility() throws {
        // A tip drawn above the filter bar hid the Library's large title: tips 6 and 8 sit under the filter
        // bar, directly above the list, as tip 7 does in Up Next.
        let library = String(try masked("YourPods/YourPods/Views/LibraryView.swift"))
        XCTAssertEqual(library.components(separatedBy: "LibraryTipRows {").count - 1, 1, "the Library hosts the tip rows once")
        XCTAssertFalse(library.contains("NotificationsTipRow(") || library.contains("GroupsTipRow("), "built inside LibraryTipRows")
        let banner = try XCTUnwrap(library.range(of: "ImportProgressBanner("), "premise: the import banner")
        let filters = try XCTUnwrap(library.range(of: "ScrollView(.horizontal"), "premise: the filter bar")
        let row = try XCTUnwrap(library.range(of: "LibraryTipRows {"))
        let offline = try XCTUnwrap(library.range(of: "OfflineBanner {"), "premise: the connectivity banner")
        let list = try XCTUnwrap(library.range(of: "groupedListView\n"), "premise: the list")
        XCTAssertLessThan(banner.lowerBound, filters.lowerBound, "premise: the import banner is above the filter bar")
        XCTAssertLessThan(filters.lowerBound, row.lowerBound, "below the filter bar")
        XCTAssertLessThan(row.lowerBound, offline.lowerBound, "above the connectivity banner")
        XCTAssertLessThan(offline.lowerBound, list.lowerBound, "and so above the list")
        let tip = String(try masked("YourPods/YourPods/Tips/NotificationsTip.swift"))
        for part in [".task(id: Inputs(", "notificationSettings().authorizationStatus", "TipsCenter.shared.setEligible(.notifications, verdict == .eligible)",
                     "self.verdict = verdict",
                     "if verdict == .retire { TipsCenter.shared.featureUsed(.newEpisodeNotifications) }"] {
            XCTAssertTrue(tip.contains(part), "the row: \(part)")
        }
    }

    // MARK: - Up Next (tip 7)

    private static let queueView = "YourPods/YourPods/Views/QueueView.swift"

    func test_everyUpNextReorderAndPlayNext_retiresTip7() throws {
        let lines = String(try masked(Self.queueView)).components(separatedBy: "\n")
        let calls = [".moveQueueItems(", ".moveToTop(", ".playNextClipRow("]
        let sites = lines.indices.filter { index in calls.contains { lines[index].contains($0) } }
        // The legacy onMove, the iOS 27 container's accepted move, the two Mac RowMove steps, the episode row's Play Next menu
        // button and VoiceOver action, and the clip row's .playNext case (its menu button, VoiceOver action and keyboard all
        // go through it).
        XCTAssertEqual(sites.count, 7, "premise: Up Next's reorder and Play Next sites (\(sites.map { $0 + 1 }))")
        for site in sites {
            let window = lines[site...min(lines.count - 1, site + 3)].joined(separator: "\n")
            XCTAssertTrue(window.contains("TipsCenter.shared.featureUsed(.upNextArranged)"),
                          "QueueView.swift:\(site + 1): retire tip 7 right after \(lines[site].trimmingCharacters(in: .whitespaces))")
        }
    }

    func test_upNextTip_isAGatedFirstRowOfTheUpNextList_onEveryPlatform() throws {
        // A row above the List, directly under the navigation bar, dropped the large "Up Next" title when it grew in while
        // the screen was up (final-fix report, concern 1). It is the List's first row instead, as tip 5 is on the show page,
        // and is added only while TipKit allows it and it is not held back: an empty List row still draws a cell.
        let chars = try masked(Self.queueView, keepStrings: true)
        let text = String(chars)
        let compact = text.filter { !$0.isWhitespace }
        let row = "YourPodsInlineTip(UpNextGesturesTip())"
        XCTAssertEqual(text.components(separatedBy: row).count - 1, 1, "Up Next hosts the row once")
        let listOpen = try XCTUnwrap(compact.range(of: "List{"), "premise: the Up Next list")
        let gated = try XCTUnwrap(compact.range(of: "ifupNextTipDisplayable==true&&!TipsCenter.shared.isHeldBack(tipID:UpNextGesturesTip().id,now:.now){YourPodsInlineTip(UpNextGesturesTip())"),
                                  "the row is in the List only while TipKit allows tip 7 and it is not held back")
        let nowPlaying = try XCTUnwrap(compact.range(of: "Section(\"NowPlaying\")"), "premise: the Now Playing section")
        XCTAssertLessThan(listOpen.lowerBound, gated.lowerBound, "inside the List")
        XCTAssertLessThan(gated.lowerBound, nowPlaying.lowerBound, "the List's first row, outside the sections and their ForEach")
        let rowModifiers = compact[gated.upperBound..<nowPlaying.lowerBound]
        for modifier in [".listRowInsets(EdgeInsets())", ".listRowBackground(Color.clear)", ".listRowSeparator(.hidden)"] {
            XCTAssertTrue(rowModifiers.contains(modifier), "the tip draws its own card: \(modifier)")
        }
        let banner = try XCTUnwrap(compact.range(of: "QueueInfoBanner{"), "premise: the one-time banner")
        XCTAssertLessThan(banner.lowerBound, listOpen.lowerBound, "nothing of tip 7 sits above the List any more")
        // The eligibility task and the displayable watcher hang off the List, which is always there: on the gated row they
        // would never run, and the tip could never become eligible.
        let listStart = try XCTUnwrap(SourceScanning.indices(of: "List {", in: chars).first)
        let open = try XCTUnwrap(chars[listStart...].firstIndex(of: "{"))
        let close = try XCTUnwrap(SourceScanning.matching(chars, open: open), "the List's closing brace")
        let afterList = String(chars[close...])
        let title = try XCTUnwrap(afterList.range(of: ".navigationTitle(\"Up Next\")"), "premise: the title")
        let listModifiers = afterList[..<title.lowerBound]
        XCTAssertTrue(listModifiers.contains(".task(id: UpNextTipKey(count: playerManager.audioManager.queue.count, bannerGone: hasSeenQueueMessage))"),
                      "the eligibility task is on the List")
        XCTAssertTrue(listModifiers.contains("TipsCenter.shared.setEligible(.upNext, UpNextTipEligibility.isEligible("))
        XCTAssertTrue(listModifiers.contains(".tipDisplayable(UpNextGesturesTip(), $upNextTipDisplayable)"), "the watcher is on the List")
        let before = text[..<(text.range(of: row)?.lowerBound ?? text.endIndex)]
        XCTAssertEqual(before.components(separatedBy: "#if").count - 1, before.components(separatedBy: "#endif").count - 1,
                       "the row is in no platform arm: iOS and the Mac both show it inline")
        // A popover on Edit swallowed the first press outside it and covered the rows.
        XCTAssertFalse(text.contains("yourPodsPopoverTip("), "no popover in Up Next")
        XCTAssertTrue(compact.contains("ToolbarItem(placement:.primaryAction){EditButton()}"), "Edit carries no tip")
    }

    func test_upNextArranged_isUsedOnlyInUpNext() throws {
        XCTAssertEqual(try recordSites(of: "featureUsed(.upNextArranged)"), ["Views/QueueView.swift": 7])
    }

    // MARK: - Library groups (tip 8)

    private static let libraryView = "YourPods/YourPods/Views/LibraryView.swift"
    private static let manageGroups = "YourPods/YourPods/Views/ManageGroupsView.swift"

    func test_groupsTip_isARowAtTheTopOfTheLibrary_andWorksOutItsEligibility() throws {
        let text = String(try masked(Self.libraryView, keepStrings: true))
        // A popover on the View Options menu never presented (iOS 27.2 simulator): tip 8 is a row under tip 6's row.
        XCTAssertFalse(text.contains("yourPodsPopoverTip("), "no popover in the Library")
        let row = try XCTUnwrap(text.range(of: "LibraryTipRows {"), "the Library hosts tips 6 and 8")
        let filters = try XCTUnwrap(text.range(of: "ScrollView(.horizontal"), "premise: the filter bar")
        XCTAssertLessThan(filters.lowerBound, row.lowerBound, "below the filter bar, above the list")
        let action = try XCTUnwrap(text[row.upperBound...].range(of: "}"))
        let body = text[row.upperBound..<action.lowerBound]
        XCTAssertTrue(body.contains("opensGenrePreview.wrappedValue = true") && body.contains("manageGroups.wrappedValue = true"),
                      "Organize by Genre asks for the preview and opens Manage Groups")
        let tip = String(try masked("YourPods/YourPods/Tips/GroupsTip.swift"))
        XCTAssertTrue(tip.contains("YourPodsInlineTip(GroupsTip())"), "drawn by the shared inline wrapper")
        // Tip 8's row is added only once tip 6 is known not to take the slot, so the two never both draw and then one
        // vanish. Tip 6's own verdict runs inside its row, which is always there.
        let compact = tip.filter { !$0.isWhitespace }
        let start = try XCTUnwrap(compact.range(of: "structLibraryTipRows:View{"), "LibraryTipRows moved or was renamed")
        let rows = compact[start.upperBound...]
        let notifications = try XCTUnwrap(rows.range(of: "NotificationsTipRow(verdict:$notificationsVerdict)"), "tip 6's row reports its verdict")
        // Decided from tip 6's own verdict, not TipKit's displayable: while tip 6's verdict was pending, TipKit's answer read
        // false, tip 8's row mounted and TipKit drew both; pulling tip 8 then cost tip 6 its day and left the Library empty
        // (normal-mode probe, 2 of 5 launches).
        let slot = try XCTUnwrap(rows.range(of: "ifTipSlot.secondMayShow(firstDisplayable:NotificationsTipEligibility.takesTheSlot(verdict:notificationsVerdict,invalidated:TipsCenter.shared.isInvalidated(NotificationsTip())),firstHeldBack:TipsCenter.shared.isHeldBack(tipID:NotificationsTip().id,now:.now)){GroupsTipRow(onOrganizeByGenre:onOrganizeByGenre)}"),
                                 "tip 8's row only once tip 6's verdict leaves the slot")
        XCTAssertLessThan(notifications.lowerBound, slot.lowerBound, "tip 6 first")
        XCTAssertFalse(rows.contains("tipDisplayable(NotificationsTip()"), "not TipKit's displayable")
        XCTAssertTrue(text.contains(".task(id: GroupsTipKey(followed: podcastManager.subscriptions.count, groups: groups.count))"))
        XCTAssertTrue(text.contains("TipsCenter.shared.setEligible(.groups, verdict == .eligible)"))
        XCTAssertTrue(text.contains("if verdict == .retire { TipsCenter.shared.featureUsed(.groups) }"))
        XCTAssertTrue(text.contains("let sheetOpensGenrePreview = manageGroupsOpensGenrePreview"),
                      "the body reads the flag, so the sheet does not capture a stale false")
        XCTAssertTrue(text.contains("ManageGroupsView(opensGenrePreview: sheetOpensGenrePreview)"),
                      "Organize by Genre opens Manage Groups with its preview")
    }

    func test_manageGroups_retiresTip8_onEachSuccess_andOpensThePreviewWhenAsked() throws {
        let text = try masked(Self.manageGroups)
        let create = try body(of: "private func createGroup()", in: text)
        let edit = try XCTUnwrap(create.range(of: "edit { $0.create("), "premise: a group is saved")
        XCTAssertTrue(create[edit.upperBound...].contains("TipsCenter.shared.featureUsed(.groups)"), "after a group is saved")
        let organize = try body(of: "private func organizeByGenre(", in: text)
        let guardEnd = try XCTUnwrap(organize.range(of: "return\n        }"), "premise: the failure guard")
        XCTAssertTrue(organize[guardEnd.upperBound...].contains("TipsCenter.shared.featureUsed(.groups)"),
                      "after organizeUngroupedShowsByGenre succeeds, not when it fails")
        XCTAssertFalse(organize[..<guardEnd.upperBound].contains("featureUsed"))
        let appear = try body(of: ".onAppear", in: text)
        XCTAssertTrue(appear.contains("opensGenrePreview") && appear.contains("previewGenreOrganization()"),
                      "the tip's action opens the existing preview and its confirmation")
        XCTAssertEqual(try recordSites(of: "featureUsed(.groups)"), ["Views/LibraryView.swift": 1, "Views/ManageGroupsView.swift": 2])
    }

    // MARK: - Tip views stay off the playback tick

    func test_skipTipRow_storesOnlyThePodcastURL() throws {
        let path = "YourPods/YourPods/Tips/PerShowSkipTip.swift"
        let text = try masked(path)
        XCTAssertEqual(Self.storedProperties(of: "PerShowSkipTipRow", in: text), ["let podcastUrl: String?"])
        // The row and the host it builds on read no playback state, so the 2 Hz player body never re-renders them.
        for file in [path, "YourPods/YourPods/Tips/PlayingShowSettingsTipHost.swift"] {
            let source = String(try masked(file))
            for word in ["currentPosition", "currentDuration", "playbackRate"] {
                XCTAssertFalse(source.contains(word), "\(file) reads \(word)")
            }
        }
    }

    /// The stored-property declarations directly inside `type`'s body, whitespace collapsed. `var body` and any other
    /// `var` with a `{` on its line count as computed; every other `let`/`var` is stored.
    static func storedProperties(of type: String, in text: [Character]) -> [String] {
        guard let decl = SourceScanning.indices(of: "struct \(type)", in: text).first,
              let open = text[decl...].firstIndex(of: "{"),
              let close = SourceScanning.matching(text, open: open) else { return ["<\(type) not found>"] }
        var lines: [(depth: Int, text: String)] = []
        var depth = 0
        var current = ""
        var currentDepth = 0
        for c in text[(open + 1)..<close] {
            if c == "\n" {
                lines.append((currentDepth, current))
                current = ""
                currentDepth = depth
                continue
            }
            if c == "{" { depth += 1 } else if c == "}" { depth -= 1 }
            current.append(c)
        }
        lines.append((currentDepth, current))
        let declaration = /^(?:@\w+(?:\([^)]*\))?\s+)*(?:(?:private|fileprivate|internal|public)(?:\(set\))?\s+)*(let|var)\s/
        return lines.compactMap { line in
            let collapsed = line.text.split(whereSeparator: \.isWhitespace).joined(separator: " ")
            guard line.depth == 0, let match = collapsed.firstMatch(of: declaration) else { return nil }
            if match.1 == "var", collapsed.contains("{") { return nil }
            return collapsed
        }
    }

    func test_storedProperties_readsOnlyTheTypesOwnStoredDeclarations() {
        let source = """
        struct A: View {
            let podcastUrl: String?
            @State private var open = false
            var body: some View {
                let x = 1
                Color.clear
            }
        }
        """
        XCTAssertEqual(Self.storedProperties(of: "A", in: Array(source)),
                       ["let podcastUrl: String?", "@State private var open = false"])
    }
}
