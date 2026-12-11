// YourPodsTests/EpisodeExportSheetTests.swift
import XCTest
@testable import YourPods

/// Source-scan wiring for the export sheet and its entry points. The decisions the sheet
/// makes are table-tested in `EpisodeExportSheetLogicTests`; this pins that the views really use them.
final class EpisodeExportSheetTests: XCTestCase {

    // MARK: - Reading the source

    private func app(_ relative: String) throws -> String {
        var root = URL(fileURLWithPath: #filePath)
        root.deleteLastPathComponent()
        root.deleteLastPathComponent()
        return try String(contentsOf: root.appendingPathComponent("YourPods/YourPods/\(relative)"), encoding: .utf8)
    }

    private func repo(_ relative: String) throws -> String {
        var root = URL(fileURLWithPath: #filePath)
        root.deleteLastPathComponent()
        root.deleteLastPathComponent()
        return try String(contentsOf: root.appendingPathComponent(relative), encoding: .utf8)
    }

    /// The `lineCount` lines from the first line containing `marker`.
    private func window(from marker: String, in source: String, lineCount: Int) throws -> String {
        let lines = source.components(separatedBy: "\n")
        let start = try XCTUnwrap(lines.firstIndex { $0.contains(marker) }, "no line contains \(marker)")
        return lines[start..<min(start + lineCount, lines.count)].joined(separator: "\n")
    }

    /// The text between the first `start` and the next `end` after it.
    private func slice(from start: String, to end: String, in source: String) throws -> String {
        let from = try XCTUnwrap(source.range(of: start), "missing \(start)")
        let to = try XCTUnwrap(source.range(of: end, range: from.upperBound..<source.endIndex), "missing \(end) after \(start)")
        return String(source[from.lowerBound..<to.lowerBound])
    }

    private func flat(_ text: String) -> String { text.filter { !$0.isWhitespace } }

    // MARK: - The sheet

    func test_sheet_handsTheNoteToTheSharedFileExport_offTheMainActor() throws {
        let sheet = try app("Views/EpisodeExport/EpisodeExportSheet.swift")
        XCTAssertTrue(sheet.contains(".fileExport(url: $exportURL)"), "Export… reuses the existing share sheet and save panel")
        XCTAssertTrue(sheet.contains("EpisodeExportDelivery.temporaryFile("))
        XCTAssertTrue(sheet.contains("Task.detached(priority: .userInitiated)"), "building and writing stay off the main actor")
        XCTAssertTrue(sheet.contains("EpisodeNoteBuilder.build("))
        XCTAssertTrue(sheet.contains("guard session.track(url) else { return }"), "a file that finishes after the close is removed, not shown")
    }

    /// The live source gets the translation library and the listener's chosen language, or the Translations row has
    /// nothing to read. The language is resolved inside the source by `TranslationLanguage.target(chosen:preferred:)`.
    func test_sheet_passesTheTranslationLibraryAndTheChosenLanguageToTheLiveSource() throws {
        let sheet = try app("Views/EpisodeExport/EpisodeExportSheet.swift")
        let call = flat(try slice(from: "LiveEpisodeNoteSources(", to: "EpisodeNoteGatherer(", in: sheet))
        XCTAssertTrue(call.contains("translations:podcastManager.translations"), "the library")
        XCTAssertTrue(call.contains("settings.translateTargetLanguageRaw"), "the listener's chosen language, read at the time of the load")
        let gatherer = flat(try slice(from: "EpisodeNoteGatherer(", to: "self.gatherer = gatherer", in: sheet))
        XCTAssertTrue(gatherer.contains("translationsStartTicked:!settings.episodeExportUncheckedSections.contains(EpisodeNoteSection.translations.rawValue)"),
                      "a ticked Translations row starts as progress")
        XCTAssertTrue(gatherer.contains("languageName:wording.languageName"), "the row names languages with the note's wording")
        let live = try app("Services/EpisodeExport/LiveEpisodeNoteSources.swift")
        XCTAssertTrue(flat(live).contains("TranslationLanguage.target(chosen:targetLanguage(),preferred:preferredLanguages)"),
                      "the same resolution the episode page uses")
    }

    func test_sheet_savesThroughTheFolderStore_andAsksOnFailure() throws {
        let sheet = try app("Views/EpisodeExport/EpisodeExportSheet.swift")
        XCTAssertTrue(sheet.contains("allowedContentTypes: [.folder]"))
        XCTAssertTrue(sheet.contains("try folderStore.save(pickedFolder: picked)"), "a picked folder goes to the store, then the note is saved")
        XCTAssertTrue(sheet.contains("try store.save(markdown: job.markdown()"), "the store writes the note, off the main actor")
        XCTAssertTrue(sheet.contains(".alert(EpisodeExportCopy.errorTitle, isPresented: $showFolderAlert)"))
        XCTAssertTrue(sheet.contains("Text(EpisodeExportCopy.folderAlertMessage)"))
        let alert = try slice(from: ".alert(EpisodeExportCopy.errorTitle", to: "#if os(macOS)", in: sheet)
        for button in ["EpisodeExportCopy.chooseFolderButton", "EpisodeExportCopy.exportButton", #"Button("Cancel", role: .cancel)"#] {
            XCTAssertTrue(alert.contains(button), "the alert offers \(button)")
        }
    }

    /// Closing cancels the loads and removes every temporary file, and a share sheet or
    /// save panel over this sheet must not count as closing it.
    func test_sheet_closeCancelsTheLoadsAndRemovesTheFiles_butNotWhileAHandOffIsUp() throws {
        let sheet = try app("Views/EpisodeExport/EpisodeExportSheet.swift")
        XCTAssertTrue(sheet.contains(".onDisappear { closeUnlessHandingOff() }"))
        let close = try slice(from: "private func closeUnlessHandingOff()", to: "private func closeNow()", in: sheet)
        XCTAssertTrue(close.contains("guard exportURL == nil, !isChoosingFolder else {"))
        XCTAssertTrue(close.contains("closeNow()"))
        let now = try window(from: "private func closeNow()", in: sheet, lineCount: 6)
        XCTAssertTrue(now.contains("workTask?.cancel()"))
        XCTAssertTrue(now.contains("session.close { gatherer?.cancel() }"))
        let session = try app("Views/EpisodeExport/EpisodeExportSession.swift")
        XCTAssertTrue(session.contains("EpisodeExportDelivery.removeTemporaryFile("), "the session is what removes the files")
        XCTAssertTrue(session.contains("Task.detached"), "file removal runs off the main actor")
    }

    /// A deleted episode ends the sheet for good, so the loads and files are given back before `dismiss()`, even
    /// with a share sheet or save panel up (their `onDisappear` close would be skipped).
    func test_sheet_episodeGone_closesTheSessionBeforeDismissing() throws {
        let sheet = try app("Views/EpisodeExport/EpisodeExportSheet.swift")
        let gone = try slice(from: "private func closeIfTheEpisodeIsGone()", to: "private func closeUnlessHandingOff()", in: sheet)
        let close = try XCTUnwrap(gone.range(of: "closeNow()"), "the deletion path closes the session")
        let dismiss = try XCTUnwrap(gone.range(of: "dismiss()"))
        XCTAssertLessThan(close.lowerBound, dismiss.lowerBound, "closed first, then dismissed")
    }

    /// A close skipped for a hand-off is not retried from the sheet: `onChange` fires only while the view exists, which is also when
    /// a share sheet over it can report it gone, so a retry would close a live session. The session's `deinit` is the backstop
    /// (`EpisodeExportSessionTests`). This pins that nothing in the sheet closes the session when a hand-off ends.
    func test_sheet_neverClosesTheSessionWhenAHandOffEnds() throws {
        let sheet = try app("Views/EpisodeExport/EpisodeExportSheet.swift")
        XCTAssertFalse(sheet.contains(".onChange(of: exportURL)"), "a share sheet ending must not close the session")
        XCTAssertFalse(sheet.contains(".onChange(of: isChoosingFolder)"), "the folder picker ending must not close the session")
        XCTAssertFalse(sheet.contains("closePending"))
        let close = try slice(from: "private func closeUnlessHandingOff()", to: "private func closeNow()", in: sheet)
        let guardLine = try XCTUnwrap(close.range(of: "guard exportURL == nil, !isChoosingFolder else {"))
        let closeCall = try XCTUnwrap(close.range(of: "closeNow()"))
        XCTAssertLessThan(guardLine.lowerBound, closeCall.lowerBound, "closeNow() sits after the guard that returns during a hand-off")
        XCTAssertTrue(close[guardLine.lowerBound..<closeCall.lowerBound].contains("return"), "the hand-off branch returns without closing")
        XCTAssertTrue(close.contains("Self.log.debug"), "the deferral is logged")
    }

    /// The pick saves the note after it keeps the folder; dropping the call would close the picker and do nothing.
    func test_sheet_pickThenSave_savesAfterTheFolderIsKept() throws {
        let sheet = try app("Views/EpisodeExport/EpisodeExportSheet.swift")
        let pick = try slice(from: "private func handleFolderPick", to: "// MARK: - Closing", in: sheet)
        let kept = try XCTUnwrap(pick.range(of: "try folderStore.save(pickedFolder: picked)"))
        let save = try XCTUnwrap(pick.range(of: "saveToFolder()"), "the pick hands over to saveToFolder()")
        XCTAssertLessThan(kept.lowerBound, save.lowerBound)
    }

    /// A guard that fires leaves a trace in the log and in a sysdiagnose.
    func test_sheet_guardsLogBeforeTheyReturn() throws {
        let sheet = try app("Views/EpisodeExport/EpisodeExportSheet.swift")
        for marker in ["private func startGathering()", "private func export()", "private func saveToFolder()",
                       "private func handleFolderPick", "private func closeUnlessHandingOff()"] {
            let body = try slice(from: marker, to: "return", in: sheet)
            XCTAssertTrue(body.contains("Self.log."), "\(marker): the first guard that returns logs first")
        }
        let commands = try app("Mac/MacCommands.swift")
        let item = try window(from: "Button(EpisodeExportCopy.macMenuTitle)", in: commands, lineCount: 9)
        XCTAssertTrue(item.contains("Logger(subsystem"), "a menu item with no focused episode logs")
    }

    /// Simulator run, iPhone 17 portrait: the sheet opens at its `.medium` detent, and with the actions as the last rows of
    /// the Form, Save to Folder / Choose Folder… were cut off and Export… half hidden. The actions sit in a bottom bar, so
    /// every detent shows them; the rows scroll above it. A clipped layout cannot be seen from a unit test, so this pins the
    /// structure that avoids it: the form holds the rows, the bar holds the buttons and the failure line that used to
    /// be the form's footer.
    func test_sheet_pinsTheActionsInABottomBar_notAtTheEndOfTheForm() throws {
        let sheet = try app("Views/EpisodeExport/EpisodeExportSheet.swift")
        let form = try slice(from: "private func exportForm(", to: "private func rowView(", in: sheet)
        let rows = flat(try slice(from: "return Form {", to: ".formStyle(.grouped)", in: form))
        XCTAssertFalse(rows.contains("buttonRows("), "the actions are not rows of the scrolling form")
        XCTAssertFalse(rows.contains("failure"), "the failure line goes with the actions, not in a form footer")
        let bar = flat(try slice(from: ".safeAreaInset(edge: .bottom", to: ".onChange(of: gatherer.rows)", in: form))
        XCTAssertTrue(bar.contains("buttonRows(buttons)"), "Export… and Save to Folder / Choose Folder… sit in the bottom bar")
        XCTAssertTrue(bar.contains("Text(failure)"), "a failed export still says so, beside the buttons")
        XCTAssertLessThan(try XCTUnwrap(form.range(of: "Form {")).lowerBound, try XCTUnwrap(form.range(of: ".safeAreaInset(edge: .bottom")).lowerBound,
                          "the bar comes after the rows, which is the VoiceOver order")
    }

    func test_sheet_neverUnlocksUltra() throws {
        for path in ["Views/EpisodeExport/EpisodeExportSheet.swift", "Views/EpisodeExport/EpisodeExportSheetLogic.swift",
                     "Views/EpisodeExport/EpisodeExportSession.swift"] {
            XCTAssertFalse(try app(path).lowercased().contains("unlock("), "\(path) must not unlock Ultra: export only reads")
        }
    }

    func test_sheet_usesCheckboxesOnTheMac_andNeverAnimates() throws {
        let sheet = try app("Views/EpisodeExport/EpisodeExportSheet.swift")
        XCTAssertTrue(flat(sheet).contains("#ifos(macOS).toggleStyle(.checkbox)#endif"), "checkboxes on the Mac, switches elsewhere")
        for forbidden in ["withAnimation", ".animation(", ".transition("] {
            XCTAssertFalse(sheet.contains(forbidden), "Reduce Motion: the sheet draws no animation (\(forbidden))")
        }
    }

    func test_sheet_announcesTheSaveAtHighPriority_andReadsRowFailures() throws {
        let sheet = try app("Views/EpisodeExport/EpisodeExportSheet.swift")
        XCTAssertTrue(flat(sheet).contains(flat("""
            AccessibilityNotification.Announcement(
                EpisodeExportAnnouncements.highPriority(EpisodeExportCopy.saved(location: location))).post()
            """)))
        XCTAssertTrue(sheet.contains(".onChange(of: gatherer.rows) { old, new in announceFailures(from: old, to: new) }"))
    }

    /// A Mac sheet window inherits nothing, so every presenter must re-inject what the sheet reads. This pins that
    /// list: add a read to the sheet and this fails until every presenter below is updated.
    func test_sheet_environmentReads_areTheOnesThePresentersReinject() throws {
        let sheet = try app("Views/EpisodeExport/EpisodeExportSheet.swift")
        let reads = sheet.components(separatedBy: "\n").map { $0.trimmingCharacters(in: .whitespaces) }.filter { $0.hasPrefix("@Environment(") }
        XCTAssertEqual(reads.count, 5, "\(reads)")
        for expected in ["@Environment(SettingsManager.self)", "@Environment(PodcastManager.self)", "@Environment(\\.ultraStore)",
                         "@Environment(\\.transcriptPresentation)", "@Environment(\\.dismiss)"] {
            XCTAssertTrue(reads.contains { $0.hasPrefix(expected) }, expected)
        }
    }

    // MARK: - Entry points

    func test_presenters_reinjectWhatTheSheetReads() throws {
        let presenters: [(path: String, settings: String)] = [
            ("Views/EpisodeDetailSheet.swift", ".environment(settings)"),
            ("Views/Components/NowPlayingBar.swift", ".environment(settings)"),
            ("Views/PlayerView.swift", ".environment(settings)"),
            ("Mac/MacWindowHost.swift", ".environment(settingsManager)"),
        ]
        for presenter in presenters {
            let chain = flat(try window(from: "EpisodeExportSheet(episode:", in: try app(presenter.path), lineCount: 12))
            for seed in [presenter.settings, ".environment(podcastManager)", ".environment(\\.ultraStore,ultraStore)",
                         ".environment(\\.transcriptPresentation,transcriptPresentation)"] {
                XCTAssertTrue(chain.contains(flat(seed)), "\(presenter.path) must seed \(seed) on the export sheet")
            }
        }
    }

    func test_episodeSheet_offersExportInItsShareMenu() throws {
        let source = try app("Views/EpisodeDetailSheet.swift")
        let menu = try slice(from: #"Label("Share Episode""#, to: #"Image(systemName: "square.and.arrow.up")"#, in: source)
        XCTAssertTrue(menu.contains("exportSheetItem = EpisodeSheetItem(episode: episode)"))
        XCTAssertTrue(menu.contains("Label(EpisodeExportCopy.shareMenuTitle, systemImage: \"doc.text\")"))
        XCTAssertTrue(source.contains(".sheet(item: $exportSheetItem)"))
    }

    /// The episode page exports the chapters it shows (Ultra's or the publisher's), and the sheet
    /// never fetches Ultra's chapters itself.
    func test_episodePage_exportsTheChaptersItShows() throws {
        let page = try app("Views/EpisodeDetailSheet.swift")
        XCTAssertTrue(page.contains("EpisodeExportSheet(episode: item.episode, playingChapters: ultraShownChapters(for: subject).chapters)"),
                      "the page passes the list its Chapters button opens")
        let dir = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("YourPods/YourPods/Views/EpisodeExport")
        let files = try FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil).filter { $0.pathExtension == "swift" }
        XCTAssertGreaterThanOrEqual(files.count, 3, "the scan is misrooted")
        for file in files {
            XCTAssertFalse(try String(contentsOf: file, encoding: .utf8).contains("fetchUltraChapters("),
                           "\(file.lastPathComponent) must not fetch Ultra's chapters: the surface hands them over")
        }
    }

    /// The folder store's file-provider work never runs on the main actor, and that includes the picker's result.
    func test_sheet_keepsThePickedFolder_offTheMainActor() throws {
        let sheet = try app("Views/EpisodeExport/EpisodeExportSheet.swift")
        let pick = try slice(from: "private func handleFolderPick", to: "// MARK: - Closing", in: sheet)
        let detached = try XCTUnwrap(pick.range(of: "Task.detached(priority: .userInitiated)"), "the pick hops off the main actor")
        let save = try XCTUnwrap(pick.range(of: "try folderStore.save(pickedFolder: picked)"))
        XCTAssertLessThan(detached.lowerBound, save.lowerBound, "the store's save runs inside the detached task")
        XCTAssertEqual(sheet.components(separatedBy: "try folderStore.save(pickedFolder:").count - 1, 1, "one call site, and it is the detached one")
    }

    /// The launch sweep is the backstop for a temporary the session never got to remove. It runs once per process
    /// (after the startup claim), off the main actor, and not in any test host: a Mac test host is the developer's real app and
    /// must write nothing, and an iOS test host shares `tmp` with tests that hold a live `EpisodeExport-<UUID>` file.
    /// The skip is logged. `isMacUnlockTestHost` is the app's existing "running under XCTest" flag, on every platform.
    func test_launch_sweepsExportLeftovers_onceAndOffTheMainActor_andNeverInATestHost() throws {
        let appSource = try app("YourPodsApp.swift")
        let call = "EpisodeExportDelivery.sweepLeftovers("
        XCTAssertEqual(appSource.components(separatedBy: call).count - 1, 1, "one call site")
        let lines = appSource.components(separatedBy: "\n")
        let callLine = try XCTUnwrap(lines.firstIndex { $0.contains(call) })
        XCTAssertTrue(lines[callLine].contains("Task.detached(priority: .utility)"), "off the main actor, at utility priority")
        let claimLine = try XCTUnwrap(lines.firstIndex { $0.contains("guard LaunchOnce.startup.claim()") })
        XCTAssertLessThan(claimLine, callLine, "after the once-per-process claim")
        XCTAssertEqual(lines[callLine - 1].trimmingCharacters(in: .whitespaces), "if attachesSyncProfile && !isMacUnlockTestHost {",
                       "outside a Mac test host (no sync profile) and outside any XCTest host")
        XCTAssertEqual(lines[callLine + 1].trimmingCharacters(in: .whitespaces), "} else {")
        XCTAssertTrue(lines[callLine + 2].contains("Self.logger.debug(") && lines[callLine + 2].contains("launch sweep skipped"),
                      "a skipped sweep is logged at debug")
        XCTAssertTrue(appSource.contains("isMacUnlockTestHost = NSClassFromString(\"XCTestCase\") != nil"),
                      "the flag the sweep reuses is the XCTest check")
    }

    func test_miniPlayer_offersExportInItsShareSubmenu_forTheStoredEpisode() throws {
        let source = try app("Views/Components/NowPlayingBar.swift")
        let submenu = try slice(from: #"Label("Share Position""#, to: #"Label("Share…""#, in: source)
        XCTAssertTrue(submenu.contains("if let current = currentEpisode {"), "the item needs the stored episode, not the player's queue item")
        XCTAssertTrue(submenu.contains("exportSheetItem = EpisodeSheetItem(episode: current)"))
        XCTAssertTrue(source.contains("playingChapters: runOwnsPlayer ? nil : chapters"), "a run part's chapters are not the episode's")
    }

    /// The full player's Share menu is the web full player's (Share Podcast, Share Episode, Share at m:ss, Export). Every share names
    /// the episode the controls name (`playerEpisode`: the run's source while a run owns the player), never the engine's item.
    func test_fullPlayer_offersTheWebFullPlayersShareMenu() throws {
        let source = try app("Views/PlayerView.swift")
        let menu = try slice(from: "private var shareMenu: some View", to: #".macTooltip("Share")"#, in: source)
        for item in [#"Label("Share Episode""#, #"Label("Share Podcast""#, #"Label("Share Position""#,
                     #"Label(EpisodeExportCopy.shareMenuTitle, systemImage: "doc.text")"#] {
            XCTAssertTrue(menu.contains(item), item)
        }
        XCTAssertEqual(menu.components(separatedBy: "ShareRequest(").count - 1, 4, "Share Episode, Enhanced share, Share Podcast, Share Position")
        // Enhanced share follows Share Episode and shares the same whole episode, from the start.
        let enhanced = try slice(from: "EnhancedShareMenuItem(request: enhanced", to: #"Label("Share Podcast""#, in: menu)
        XCTAssertFalse(enhanced.isEmpty)
        XCTAssertLessThan(try XCTUnwrap(menu.range(of: #"Label("Share Episode""#)).lowerBound,
                          try XCTUnwrap(menu.range(of: "let enhanced = ShareRequest(kind: .episode")).lowerBound, "after Share Episode")
        XCTAssertTrue(flat(menu).contains("letenhanced=ShareRequest(kind:.episode,podcastUrl:episode.podcastUrl,episodeUrl:episode.audioUrl,episodeGuid:episode.guid,startSec:nil,"),
                      "the whole episode")
        XCTAssertTrue(flat(menu).contains("startSec:Int(playerManager.currentPosition)"), "Share Position shares where the player is")
        XCTAssertEqual(flat(menu).components(separatedBy: "episodeGuid:episode.guid").count - 1, 3, "Share Episode, Enhanced share and Share Position name the episode's guid")
        XCTAssertFalse(flat(menu).contains("item."), "a share keyed to the engine's item names a part id during a run")
        XCTAssertTrue(menu.contains("if let current = currentEpisode {"), "the export needs the stored episode")
        XCTAssertTrue(menu.contains("exportSheetItem = EpisodeSheetItem(episode: current)"))
        XCTAssertTrue(menu.contains(#"Label("Share", systemImage: "square.and.arrow.up")"#))
        XCTAssertTrue(menu.contains(#".accessibilityLabel("Share")"#), "VoiceOver names the menu, with the tooltip's words")
        XCTAssertTrue(source.contains(".sheet(item: $exportSheetItem)"))
        XCTAssertTrue(source.contains("EpisodeExportSheet(episode: item.episode, playingChapters: runOwnsPlayer ? nil : chapterCoordinator.visibleChapters)"),
                      "a run part's chapters are not the episode's")
        XCTAssertTrue(flat(source).contains("episodeCache.episode(forGuid:playerEpisode?.guid)"), "resolved once per episode, never per 2 Hz tick")
        XCTAssertTrue(flat(source).contains("ToolbarItem(placement:.primaryAction){shareMenu}"), "the menu sits in the player's toolbar")
    }

    /// The Mac player sheet is a window that inherits no custom key. The bar hands it the transcript facade, so the player's export
    /// (and its transcript reader) sees this Mac's own transcripts. It also hands over the unlock host, which `PlayerView` passes on
    /// to its transcript reader, so a Mac Extras request there presents from inside the reader.
    func test_miniPlayer_seedsTheTranscriptFacadeAndTheUnlockHostOnTheFullPlayer() throws {
        let bar = try app("Views/Components/NowPlayingBar.swift")
        for gate in [".fullScreenCover(isPresented: $showFullPlayer)", ".sheet(isPresented: $showFullPlayer)"] {
            let chain = flat(try window(from: gate, in: bar, lineCount: 16))
            XCTAssertTrue(chain.contains(flat(".environment(\\.transcriptPresentation, transcriptPresentation)")), "\(gate) must seed the facade on PlayerView")
            XCTAssertTrue(chain.contains(flat(".environment(\\.macUnlockSheetHost, macUnlockHost)")), "\(gate) must seed the unlock host on PlayerView")
        }
    }

    /// The full player is a sheet window on the Mac and inherits no focused value: it publishes the episode its controls name, so
    /// Episode › Export as Markdown… is enabled while it is key. It is not a snapshot-backed sheet.
    func test_fullPlayer_publishesItsEpisodeToTheMacEpisodeMenu() throws {
        let player = flat(try app("Views/PlayerView.swift"))
        XCTAssertTrue(player.contains(flat(".focusedSceneValue(\\.focusedEpisode, currentEpisode)")))
        XCTAssertFalse(player.contains("snapshotEpisodeActions"))
    }

    func test_macEpisodeMenu_asksTheWindowToExportTheFocusedEpisode_withoutAKeyEquivalent() throws {
        let commands = try app("Mac/MacCommands.swift")
        let item = try window(from: "Button(EpisodeExportCopy.macMenuTitle)", in: commands, lineCount: 9)
        XCTAssertTrue(item.contains("requests.exportEpisode = EpisodeSheetItem(episode: episode)"))
        XCTAssertTrue(item.contains(".disabled(snapshotEpisodeActions.map { !$0.isAvailable } ?? (focusedEpisode == nil))"))
        XCTAssertFalse(item.contains(".keyboardShortcut"), "export gets no shortcut by convention")
        XCTAssertTrue(try app("Mac/MacMenuRequests.swift").contains("var exportEpisode: EpisodeSheetItem?"))
        let host = try app("Mac/MacWindowHost.swift")
        XCTAssertTrue(host.contains(".sheet(item: $requests.exportEpisode)"))
        // The host reads the two keys where it is applied, in its own scope, and seeds them on the sheet (the `.macUnlockSheet`
        // pattern). It is never handed the store: `UltraDarkGuardTests` bans a typed `ultraStore` property and an `ultraStore:` argument.
        XCTAssertTrue(flat(host).contains("@Environment(\\.ultraStore)privatevarultraStore"))
        XCTAssertTrue(flat(host).contains("@Environment(\\.transcriptPresentation)privatevartranscriptPresentation"))
        let appSource = try app("YourPodsApp.swift")
        // From the host's call to the `#endif` that ends the Mac-only block: long enough to reach the seeds, and the seeds sit
        // after the call, which is where the host reads them from.
        let hosted = flat(try slice(from: ".modifier(MacWindowHost(", to: "#endif", in: appSource))
        XCTAssertTrue(hosted.contains(".environment(\\.ultraStore,ultraStore)"), "the app seeds the store key after the host, where the host reads it")
        XCTAssertTrue(hosted.contains(".environment(\\.transcriptPresentation,transcriptPresentation)"))
        XCTAssertFalse(hosted.contains("ultraStore:"), "the host is not handed the store as an argument: UltraDarkGuardTests forbids it")
    }

    // MARK: - Settings row

    func test_displayName_isTheFolderName_orNotSet() {
        let table: [(why: String, name: String?, expected: String)] = [
            ("a folder", "Vault", "Vault"),
            ("padding is trimmed", "  Vault \n", "Vault"),
            ("no folder", nil, "Not set"),
            ("EDGE: an empty name", "", "Not set"),
            ("EDGE: a blank name", "   ", "Not set"),
        ]
        for row in table {
            XCTAssertEqual(ExportFolderSettingsRow.displayName(row.name), row.expected, row.why)
        }
    }

    func test_footer_isTheSpecSentence() {
        XCTAssertEqual(ExportFolderSettingsRow.footer,
                       "Saved episodes go into a YourPods folder inside this one. Choose your Obsidian vault to see them in Obsidian.")
        XCTAssertEqual(ExportFolderSettingsRow.title, "Export Folder")
    }

    func test_notesSection_carriesTheExportFolderRow_andKeepsItsOwnFooters() throws {
        let settings = try app("Views/SettingsView.swift")
        // `// MARK: - Notes` to `// MARK: - Siri & Shortcuts`: only the closing brace of the
        // syncAndAccount gate and the opening `if pane.shows(.general) {` sit between the Notes section and the next MARK.
        let notes = try slice(from: "// MARK: - Notes", to: "// MARK: - Siri & Shortcuts", in: settings)
        XCTAssertTrue(notes.contains("ExportFolderSettingsRow()"), "the row sits in the Notes section")
        let section = try slice(from: "ExportFolderSettingsRow()", to: "} footer: {", in: notes)
        XCTAssertFalse(section.contains("Section {"), "the row is inside the Notes section, before its header and footer")
        XCTAssertTrue(notes.contains("Text(ExportFolderSettingsRow.footer)"), "its footer sentence sits beneath the existing ones")
        XCTAssertTrue(notes.contains("Obsidian vault name for one-tap export."), "the gPodder footer keeps its words")
        XCTAssertTrue(notes.contains("Set your Obsidian vault name to enable export."), "the other footer keeps its words")
    }

    func test_row_choosesAFolderThroughItsOwnImporter_andLeavesBookmarksToTheStore() throws {
        let row = try app("Views/EpisodeExport/ExportFolderSettingsRow.swift")
        let chooser = try slice(from: "Button(EpisodeExportCopy.chooseFolderButton)", to: "if store.isSet", in: row)
        XCTAssertTrue(chooser.contains(".fileImporter(isPresented: $isChoosing, allowedContentTypes: [.folder]"),
                      "the picker hangs on the button: the Settings form already owns a file panel")
        XCTAssertTrue(row.contains("try store.save(pickedFolder: picked)"))
        XCTAssertTrue(row.contains("store.clear()"))
        XCTAssertTrue(row.contains(#"Button("Remove")"#), "Remove is the catalog's existing key")
        XCTAssertTrue(chooser.contains(".accessibilityHint("), "Choose Folder… says what it opens")
        XCTAssertTrue(row.contains(".accessibilityLabel(String(localized: \"export.a11y.removeFolder\""), "Remove says what it removes")
        for forbidden in ["startAccessingSecurityScopedResource", "bookmarkData", ".fileExport(url:"] {
            XCTAssertFalse(row.contains(forbidden), "\(forbidden) belongs to the store or the export sheet, not this row")
        }
    }

    func test_row_keepsThePickedFolder_offTheMainActor() throws {
        let row = try app("Views/EpisodeExport/ExportFolderSettingsRow.swift")
        let pick = try slice(from: "private func handlePick", to: "\n    }\n", in: row)
        let detached = try XCTUnwrap(pick.range(of: "Task.detached(priority: .userInitiated)"),
                                     "the store's bookmarking is file-provider IPC: it hops off the main actor")
        let save = try XCTUnwrap(pick.range(of: "try store.save(pickedFolder: picked)"))
        XCTAssertLessThan(detached.lowerBound, save.lowerBound, "the save runs inside the detached task")
        XCTAssertEqual(pick.components(separatedBy: "store.save(pickedFolder:").count - 1, 1, "and nowhere else")
        XCTAssertTrue(pick.contains(".value"), "the main actor awaits the result to update its state")
    }

    func test_row_readsTheNameFromSettings_notFromItsOwnState() throws {
        let row = try app("Views/EpisodeExport/ExportFolderSettingsRow.swift")
        XCTAssertTrue(row.contains("store.displayName"), "the name is read through SettingsManager's observation, so a refresh shows")
        XCTAssertFalse(row.contains("@State private var name"), "no cached copy of the folder name")
        XCTAssertFalse(row.contains("@State private var folderName"), "no cached copy of the folder name")
    }

    func test_settingsForm_keepsExactlyOneFileImporterOfItsOwn() throws {
        let settings = try app("Views/SettingsView.swift")
        XCTAssertEqual(settings.components(separatedBy: ".fileImporter(").count - 1, 1,
                       "a second importer on the form would shadow the OPML one: new pickers go on their own views")
    }

    func test_rowFileIsOnTheLocalizationGuardsAllowlist_too() throws {
        let list = try repo("Translations/localized-files.txt")
        XCTAssertTrue(list.components(separatedBy: "\n").contains("YourPods/YourPods/Views/EpisodeExport/ExportFolderSettingsRow.swift"))
    }

    func test_sheetFileIsOnTheLocalizationGuardsAllowlist() throws {
        let list = try repo("Translations/localized-files.txt")
        XCTAssertTrue(list.components(separatedBy: "\n").contains("YourPods/YourPods/Views/EpisodeExport/EpisodeExportSheet.swift"),
                      "its accessibility strings are scanned by LocalizationAccessibilityGuardTests only once it is listed")
    }
}
