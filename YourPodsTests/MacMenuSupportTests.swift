import XCTest
@testable import YourPods

final class MacMenuSupportTests: XCTestCase {
    func test_requestLibrarySearch_opensLibrary_andRaisesTheRequest() {
        let nav = NavigationState(startPage: "home", visible: [.home, .library])
        XCTAssertFalse(nav.librarySearchRequested)
        nav.requestLibrarySearch()
        XCTAssertEqual(nav.selectedTab, .library)
        XCTAssertTrue(nav.librarySearchRequested)
    }

    func test_requestLibrarySearch_withLibraryHidden_presentsItModally() {
        let nav = NavigationState(startPage: "home", visible: [.home, .upNext])
        nav.requestLibrarySearch()
        XCTAssertEqual(nav.modalDestination, .library)
        XCTAssertTrue(nav.librarySearchRequested)
    }

    // MARK: - A Find request expires

    /// With no main window open, Edit › Find raises the request and nothing consumes it. The
    /// stamp lets the consumer drop it later, so a window that opens minutes after the
    /// click does not put the cursor in the search field by itself.
    func test_consumeLibrarySearchRequest_freshRequest_isConsumed_andClears() {
        let nav = NavigationState(startPage: "home", visible: [.home, .library])
        let clicked = Date(timeIntervalSince1970: 1_000_000)
        nav.requestLibrarySearch(now: clicked)

        XCTAssertTrue(nav.consumeLibrarySearchRequest(now: clicked.addingTimeInterval(0.5)), "a fresh request opens the field")
        XCTAssertFalse(nav.librarySearchRequested, "consuming clears the flag")
        XCTAssertNil(nav.librarySearchRequestedAt, "consuming clears the stamp")
    }

    func test_consumeLibrarySearchRequest_EDGE_secondConsume_returnsFalse() {
        let nav = NavigationState(startPage: "home", visible: [.home, .library])
        let clicked = Date(timeIntervalSince1970: 1_000_000)
        nav.requestLibrarySearch(now: clicked)
        XCTAssertTrue(nav.consumeLibrarySearchRequest(now: clicked))

        XCTAssertFalse(nav.consumeLibrarySearchRequest(now: clicked), "one request opens the field once")
    }

    func test_consumeLibrarySearchRequest_EDGE_staleRequest_returnsFalse_andStillClears() {
        let nav = NavigationState(startPage: "home", visible: [.home, .library])
        let clicked = Date(timeIntervalSince1970: 1_000_000)
        nav.requestLibrarySearch(now: clicked)

        let later = clicked.addingTimeInterval(NavigationState.librarySearchRequestLifetime + 0.1)
        XCTAssertFalse(nav.consumeLibrarySearchRequest(now: later), "a request older than the lifetime does not open the field")
        XCTAssertFalse(nav.librarySearchRequested, "a stale request is still cleared")
        XCTAssertNil(nav.librarySearchRequestedAt, "a stale stamp is still cleared")
    }

    func test_consumeLibrarySearchRequest_EDGE_noRequest_returnsFalse() {
        let nav = NavigationState(startPage: "home", visible: [.home, .library])
        XCTAssertFalse(nav.consumeLibrarySearchRequest(now: Date(timeIntervalSince1970: 1_000_000)))
        XCTAssertFalse(nav.librarySearchRequested)
        XCTAssertNil(nav.librarySearchRequestedAt)
    }

    func test_libraryAndDetailSheet_wireTheMenuSupport() throws {
        var root = URL(fileURLWithPath: #filePath)
        root.deleteLastPathComponent()
        root.deleteLastPathComponent()
        let views = root.appendingPathComponent("YourPods/YourPods/Views")
        let library = try String(contentsOf: views.appendingPathComponent("LibraryView.swift"), encoding: .utf8)
        XCTAssertTrue(library.contains(".searchable(text: $searchText, isPresented: $isSearchPresented,"))
        XCTAssertTrue(library.contains("navigationState.consumeLibrarySearchRequest()"), "the request is one-shot and expires")
        let sheet = try String(contentsOf: views.appendingPathComponent("EpisodeDetailSheet.swift"), encoding: .utf8)
        XCTAssertTrue(sheet.contains(".focusedSceneValue(\\.focusedEpisode, episode)"))
        XCTAssertTrue(sheet.contains("EpisodeDetailSheetHelper.markPlayed(episode, player: playerManager, podcast: podcastManager)"))
    }

    // MARK: - Open Player (Controls menu)

    @MainActor
    func test_openPlayer_switchesToTheTab_orPresentsASheet_byWhetherPlayerIsVisible() {
        let rows: [(why: String, visible: [TabDestination], tab: TabDestination, modal: TabDestination?)] = [
            ("the tab bar has not published yet: reads as visible", [], .player, nil),
            ("Player is hidden (the default): a sheet", [.home, .library, .upNext, .addPodcasts], .home, .player),
            ("the user made Player a tab: switch to it", [.home, .player], .player, nil),
        ]
        for row in rows {
            let nav = NavigationState(startPage: "home", visible: row.visible)
            nav.openPlayer()
            #if os(macOS)
            XCTAssertTrue(nav.consumeOpenPlayerRequest(isMainWindowVisible: true), row.why)
            #endif
            XCTAssertEqual(nav.selectedTab, row.tab, row.why)
            XCTAssertEqual(nav.modalDestination, row.modal, row.why)
        }
    }

    #if os(macOS)
    /// The scene consumes before routing; a closed window has no consumer and must not leave
    /// Player in the sheet binding. The two-second boundary matches the Find request.
    func test_openPlayerRequest_routesOnlyWhenTheSceneConsumesAFreshRequest() {
        let rows: [(delay: TimeInterval, fresh: Bool)] = [(0, true), (2, true), (2.001, false), (300, false)]
        let clicked = Date(timeIntervalSince1970: 1_000_000)
        for row in rows {
            let nav = NavigationState(startPage: "home", visible: [.home, .library])
            nav.openPlayer(now: clicked)
            XCTAssertEqual(nav.selectedTab, .home, "a menu request waits for the live scene")
            XCTAssertNil(nav.modalDestination, "a closed window must not retain a Player sheet")

            // Reopening publishes the scene's tabs before taking the pending menu request.
            nav.publish(visibleDestinations: [.home, .library])
            XCTAssertEqual(nav.consumeOpenPlayerRequest(isMainWindowVisible: true, now: clicked.addingTimeInterval(row.delay)), row.fresh,
                           "delay \(row.delay)")
            XCTAssertEqual(nav.modalDestination, row.fresh ? .player : nil, "delay \(row.delay)")
            nav.modalDestination = nil
            XCTAssertFalse(nav.consumeOpenPlayerRequest(isMainWindowVisible: true, now: clicked.addingTimeInterval(row.delay)), "one-shot")
            XCTAssertNil(nav.modalDestination, "consuming twice cannot reopen the dismissed sheet")
        }
    }

    func test_openPlayerRequest_retainedClosedScene_cannotConsumeBeforeReopening() {
        let clicked = Date(timeIntervalSince1970: 1_000_000)
        for delay in [0.5, 3.0] {
            let nav = NavigationState(startPage: "home", visible: [.home, .library])
            nav.openPlayer(now: clicked)
            XCTAssertFalse(nav.consumeOpenPlayerRequest(isMainWindowVisible: false, now: clicked.addingTimeInterval(0.25)))
            XCTAssertNil(nav.modalDestination, "retained content in a closed window cannot present")
            XCTAssertEqual(nav.openPlayerRequestedAt, clicked, "the closed scene leaves the request for a live consumer")
            XCTAssertEqual(nav.consumeOpenPlayerRequest(isMainWindowVisible: true, now: clicked.addingTimeInterval(delay)), delay == 0.5)
            XCTAssertEqual(nav.modalDestination, delay == 0.5 ? .player : nil)
        }
    }

    func test_openPlayerRequest_withNoRequest_doesNotChangeOrdinaryPlayerNavigation() {
        let nav = NavigationState(startPage: "home", visible: [.home, .library])
        nav.go(to: .player)
        XCTAssertFalse(nav.consumeOpenPlayerRequest(isMainWindowVisible: true))
        XCTAssertEqual(nav.modalDestination, .player, "ordinary navigation does not expire")
    }

    func test_openPlayerRequest_expiredRequest_doesNotReplaceAnExistingModal() {
        let nav = NavigationState(startPage: "home", visible: [.home])
        let clicked = Date(timeIntervalSince1970: 1_000_000)
        nav.openPlayer(now: clicked)
        nav.go(to: .library)
        XCTAssertFalse(nav.consumeOpenPlayerRequest(isMainWindowVisible: true, now: clicked.addingTimeInterval(3)))
        XCTAssertEqual(nav.modalDestination, .library)
    }
    #endif

    func test_controlsMenu_hasOpenPlayerOnCommandL_enabledWhileSomethingIsLoaded() throws {
        let commands = try appSource("Mac/MacCommands.swift")
        XCTAssertTrue(commands.contains(#"Button("Open Player") { navigation.openPlayer() }"#))
        XCTAssertTrue(commands.contains(#".keyboardShortcut("l")"#), "⌘L opens the player, as Music's Go to Current Song does")
        XCTAssertTrue(commands.contains(".disabled(!state.hasCurrentEpisode)"))
    }

    // MARK: - Episode menu providers

    /// The menu acts on `focusedEpisode`. These are the places that provide it. Whether focus then
    /// reaches a row is a real-Mac check; this pins that the providers exist.
    func test_episodeMenu_hasProvidersBeyondTheDetailSheet() throws {
        let row = try appSource("Views/EpisodeRow.swift")
        XCTAssertTrue(row.contains(".focusedValue(\\.focusedEpisode, episode)"), "a focused episode row feeds the Episode menu")
        let bar = try appSource("Views/Components/NowPlayingBar.swift")
        XCTAssertTrue(bar.contains(".focusedSceneValue(\\.focusedEpisode, currentEpisode)"), "the mini player's episode feeds it when nothing else is focused")
        let player = try appSource("Views/PlayerView.swift")
        XCTAssertTrue(player.contains(".focusedSceneValue(\\.focusedEpisode, currentEpisode)"), "the full player's episode feeds it while its window is key")
        let sheet = try appSource("Views/EpisodeDetailSheet.swift")
        XCTAssertTrue(sheet.contains(".focusedSceneValue(\\.focusedEpisode, episode)"), "the detail sheet still does")
    }

    func test_episodeRowMenu_offersHideOnTheMac() throws {
        let row = try appSource("Views/EpisodeRow.swift")
        let hide = try NSRegularExpression(pattern: #"#if os\(macOS\)\s*(//[^\n]*\n\s*)*Button \{ onMenuAction\(\.hide\) \}"#)
        XCTAssertNotNil(hide.firstMatch(in: row, range: NSRange(row.startIndex..., in: row)),
                        "Hide is swipe-only on the Mac otherwise, and a swipe is a trackpad gesture")
    }

    // MARK: - Ultra menu items (26.10.1)

    /// `MacCommands` source with its comment lines dropped and every run of whitespace squeezed to one space.
    private func commandsCode() throws -> String {
        let source = try appSource("Mac/MacCommands.swift")
        let lines = source.components(separatedBy: "\n").filter { !$0.trimmingCharacters(in: .whitespaces).hasPrefix("//") }
        return lines.joined(separator: "\n").split(whereSeparator: { $0.isWhitespace }).joined(separator: " ")
    }

    /// The text between the braces that open after `marker`, balanced; nil when `marker` is absent.
    private func bodies(after marker: String, in code: String) -> [String] {
        var found: [String] = []
        var searchStart = code.startIndex
        while let hit = code.range(of: marker, range: searchStart..<code.endIndex) {
            searchStart = hit.upperBound
            guard let open = code[hit.upperBound...].firstIndex(of: "{") else { break }
            var depth = 0
            var cursor = open
            while cursor < code.endIndex {
                if code[cursor] == "{" { depth += 1 } else if code[cursor] == "}" {
                    depth -= 1
                    if depth == 0 { break }
                }
                cursor = code.index(after: cursor)
            }
            guard cursor < code.endIndex else { break }
            found.append(String(code[code.index(after: open)..<cursor]))
        }
        return found
    }

    func test_ultraMenuItems_existOnlyWhileUltraIsOn() throws {
        let code = try commandsCode()
        XCTAssertTrue(code.contains("@FocusedValue(\\.ultraMenuEnabled) private var ultraMenuEnabled"))
        let gated = bodies(after: "if ultraMenuEnabled == true", in: code)
        XCTAssertEqual(gated.count, 2, "one gate in the Episode menu and one in the Controls menu")
        XCTAssertTrue(gated.contains { $0.contains("UltraCardCopy.unlockTitle") }, "Unlock with Ultra sits inside a gate")
        XCTAssertTrue(gated.contains { $0.contains("UltraPageCopy.stopMoment") && $0.contains("UltraPageCopy.stopTopic") },
                      "Stop sits inside a gate")
        var outside = code
        for body in gated { outside = outside.replacingOccurrences(of: body, with: "") }
        for name in ["UltraCardCopy", "UltraPageCopy.stop", "ultraUnlockCommand?", "ultraStopCommand?"] {
            XCTAssertFalse(outside.contains(name), "\(name) is named outside the gates")
        }
    }

    func test_episodeMenu_unlockWithUltra_runsTheCardsOwnPress() throws {
        let code = try commandsCode()
        XCTAssertTrue(code.contains("@FocusedValue(\\.ultraUnlockCommand) private var ultraUnlockCommand"))
        let gated = try XCTUnwrap(bodies(after: "if ultraMenuEnabled == true", in: code).first { $0.contains("UltraCardCopy.unlockTitle") })
        XCTAssertTrue(gated.contains("Button(UltraCardCopy.unlockTitle) { ultraUnlockCommand?.perform() }"),
                      "the item runs the card's own press, so the confirmation and ultraInstantUnlock apply as for a click")
        XCTAssertTrue(gated.contains(".disabled(ultraUnlockCommand == nil)"), "dimmed when the card would not act")
        XCTAssertTrue(gated.contains(#".keyboardShortcut("u", modifiers: [.command, .shift])"#), "Shift-Command-U")
        let episode = try XCTUnwrap(bodies(after: #"CommandMenu("Episode")"#, in: code).first)
        XCTAssertTrue(episode.contains("UltraCardCopy.unlockTitle"), "in the Episode menu")
    }

    func test_controlsMenu_stopNamesTheRunsKind_andIsEnabledOnlyWhileARunOwnsThePlayer() throws {
        let code = try commandsCode()
        XCTAssertTrue(code.contains("@FocusedValue(\\.ultraStopCommand) private var ultraStopCommand"))
        let gated = try XCTUnwrap(bodies(after: "if ultraMenuEnabled == true", in: code).first { $0.contains("UltraPageCopy.stopMoment") })
        XCTAssertTrue(gated.contains("Button(ultraStopCommand?.kind == .topic ? UltraPageCopy.stopTopic : UltraPageCopy.stopMoment) { ultraStopCommand?.perform() }"),
                      "the title names the run's kind, Stop Moment when there is no run")
        XCTAssertTrue(gated.contains(".disabled(ultraStopCommand == nil)"), "enabled only while a run owns the player")
        XCTAssertFalse(gated.contains(".keyboardShortcut("), "Command-period is the system's Cancel key: Stop has no key")
        let controls = try XCTUnwrap(bodies(after: #"CommandMenu("Controls")"#, in: code).first)
        XCTAssertTrue(controls.contains("UltraPageCopy.stopMoment"), "in the Controls menu")
    }

    func test_macCommands_neverNamesTheUltraStoreOrTheRunPlayer() throws {
        let code = try commandsCode()
        for name in ["ultraStore", "UltraStore", "ultraRun", "UltraRunPlayer"] {
            XCTAssertFalse(code.contains(name), "the menu reads the store and the run through focused values, never \(name)")
        }
    }

    /// The Ultra stop command is equal when it names the same kind, so the mini player's 2 Hz body passes publish a value the
    /// focus system sees as unchanged (its `perform` always stops the same run player).
    @MainActor
    func test_ultraStopCommand_isEqualByKindAlone() {
        let moment = UltraStopCommand(kind: .moment) {}
        XCTAssertEqual(moment, UltraStopCommand(kind: .moment) { _ = 1 })
        XCTAssertNotEqual(moment, UltraStopCommand(kind: .topic) {})
    }

    /// Every `.keyboardShortcut` written in `Mac/MacCommands.swift` binds a different key and modifier pair. A binding by a literal is
    /// read from the source. The one binding by expression, `destinationKeys[index]` (Command-1 to Command-9), is read from the
    /// `destinationKeys` literal; any other expression fails the test rather than being skipped. It reads that one file only: it cannot
    /// see a shortcut declared in another file, a system menu's own, or whether the items are on screen together.
    func test_menuKeyEquivalents_areUnique() throws {
        let code = try commandsCode()
        let pattern = try NSRegularExpression(pattern: #"\.keyboardShortcut\(([^)]*)\)"#)
        let calls = pattern.matches(in: code, range: NSRange(code.startIndex..., in: code)).compactMap {
            Range($0.range(at: 1), in: code).map { String(code[$0]) }
        }
        XCTAssertEqual(calls.count, code.components(separatedBy: ".keyboardShortcut(").count - 1, "every call was read")
        func pair(_ arguments: String) -> String? {
            let parts = arguments.components(separatedBy: ", modifiers:")
            let key = parts[0].trimmingCharacters(in: .whitespaces)
            guard !key.hasPrefix("Self.") else {
                XCTAssertEqual(key, "Self.destinationKeys[index]", "a key bound by an expression this test cannot read")
                return nil
            }
            var modifiers: Set<String> = ["command"]
            if parts.count > 1 {
                let list = parts[1].trimmingCharacters(in: CharacterSet(charactersIn: " []"))
                modifiers = Set(list.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces).replacingOccurrences(of: ".", with: "") })
            }
            return key.replacingOccurrences(of: "\"", with: "").replacingOccurrences(of: ".", with: "") + "|" + modifiers.sorted().joined(separator: "+")
        }
        let literal = calls.compactMap(pair)
        XCTAssertTrue(literal.contains("u|command+shift"), "Unlock with Ultra is read as Shift-Command-U")
        XCTAssertTrue(literal.contains("f|command") && literal.contains("space|"), "the normaliser reads a bare key and an empty modifier list")
        let keysLiteral = try XCTUnwrap(code.range(of: #"destinationKeys: \[KeyEquivalent\] = \[([^\]]*)\]"#, options: .regularExpression)
            .map { String(code[$0]) }, "MacCommands lost its destinationKeys literal")
        let digits = keysLiteral.components(separatedBy: "\"").enumerated().filter { $0.offset % 2 == 1 }.map { "\($0.element)|command" }
        XCTAssertEqual(digits.count, 9, "Command-1 to Command-9, one per visible destination the menu can show")
        let all = literal + digits
        XCTAssertEqual(all.count, Set(all).count, "a key equivalent is bound twice: \(all.sorted())")
    }

    private func appSource(_ relative: String) throws -> String {
        var root = URL(fileURLWithPath: #filePath)
        root.deleteLastPathComponent()
        root.deleteLastPathComponent()
        return try String(contentsOf: root.appendingPathComponent("YourPods/YourPods/\(relative)"), encoding: .utf8)
    }
}
