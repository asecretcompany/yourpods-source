import XCTest
@testable import YourPods

/// Add to Playlist: what the two entry functions do with a draft (`addToSavedList`, `createSavedList`), the words the
/// result is announced in, the draft the full player builds, and, read from source, that every place that offers the action
/// is wired. A playlist is a saved list in code (`SavedList…`), never `Playlist…`.
@MainActor
final class AddToSavedListSheetTests: XCTestCase {

    private var directory: URL!
    private var libraries: [SavedListLibrary] = []
    private var tick = 0

    override func setUp() async throws {
        try await super.setUp()
        directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("add-to-saved-list-\(UUID().uuidString)", isDirectory: true)
        libraries = []
        tick = 0
    }

    override func tearDown() async throws {
        for library in libraries { await library.flushPendingWrites() }
        try? FileManager.default.removeItem(at: directory)
        directory = nil
        libraries = []
        try await super.tearDown()
    }

    // MARK: - Helpers

    /// A clock that moves one second on every read, so no two lists share a `createdAt`.
    private func nextDate() -> Date {
        tick += 1
        return Date(timeIntervalSinceReferenceDate: 800_000_000 + Double(tick))
    }

    private func makeLibrary() -> SavedListLibrary {
        let library = SavedListLibrary(store: SavedListFileStore(directory: directory), now: { [unowned self] in self.nextDate() })
        libraries.append(library)
        return library
    }

    private func episode(_ n: Int) -> SavedListItemDraft {
        SavedListItemDraft(podcastUrl: "https://feed.example/rss", episodeUrl: "https://cdn.example/ep-\(n).mp3",
                           episodeGuid: "guid-\(n)", title: "Episode \(n)", podcastTitle: "Show",
                           artUrl: "https://cdn.example/art.jpg", clip: nil)
    }

    /// A playlist with the given name and no items.
    private func emptyList(_ name: String, in library: SavedListLibrary) throws -> SavedList {
        try library.create(name: name, drafts: [])
    }

    // MARK: - Adding to a playlist

    func test_add_toList_isAdded() throws {
        let library = makeLibrary()
        let list = try emptyList("Road trip", in: library)

        let result = addToSavedList(episode(1), listId: list.id, library: library)

        XCTAssertEqual(result, .added(listName: "Road trip"))
        XCTAssertEqual(library.list(list.id)?.items.map(\.episodeUrl), ["https://cdn.example/ep-1.mp3"],
                       "the row went on the end of the list")
    }

    func test_add_twice_isAlreadyThere() throws {
        let library = makeLibrary()
        let list = try emptyList("Road trip", in: library)
        XCTAssertEqual(addToSavedList(episode(1), listId: list.id, library: library), .added(listName: "Road trip"))

        let second = addToSavedList(episode(1), listId: list.id, library: library)

        XCTAssertEqual(second, .alreadyThere(listName: "Road trip"))
        XCTAssertEqual(library.list(list.id)?.items.count, 1, "nothing was written the second time")
    }

    func test_add_toFullList_isFull() throws {
        let library = makeLibrary()
        let full = try library.create(name: "Everything", drafts: (1...SavedListRules.maxItems).map(episode))
        XCTAssertEqual(full.items.count, 500, "the fixture really is at the cap")

        let result = addToSavedList(episode(501), listId: full.id, library: library)

        XCTAssertEqual(result, .full(listName: "Everything"))
        XCTAssertEqual(library.list(full.id)?.items.count, 500, "the 501st row was not written")
    }

    func test_add_toAMissingList_isNotFound() {
        let library = makeLibrary()

        XCTAssertEqual(addToSavedList(episode(1), listId: "no-such-list", library: library), .failed(.notFound))
    }

    // MARK: - Making a playlist from the item

    func test_create_withDraft_holdsTheItem() throws {
        let library = makeLibrary()

        let result = createSavedList(named: "  Commute  ", with: episode(7), library: library)

        XCTAssertEqual(result, .created(listName: "Commute"), "the name the list holds is the trimmed one")
        XCTAssertEqual(library.lists.count, 1)
        XCTAssertEqual(library.lists.first?.items.map(\.episodeUrl), ["https://cdn.example/ep-7.mp3"],
                       "the new playlist already holds the item it was made for")
    }

    func test_create_atLimit_isTooManyLists() throws {
        let library = makeLibrary()
        for n in 1...SavedListRules.maxLists { _ = try emptyList("List \(n)", in: library) }
        XCTAssertEqual(library.lists.count, 100, "the fixture really is at the cap")

        let result = createSavedList(named: "One more", with: episode(1), library: library)

        XCTAssertEqual(result, .failed(.tooManyLists))
        XCTAssertEqual(library.lists.count, 100, "nothing was made")
    }

    func test_create_withABlankName_isInvalidName() {
        let library = makeLibrary()

        XCTAssertEqual(createSavedList(named: "   ", with: episode(1), library: library), .failed(.invalidName))
        XCTAssertTrue(library.lists.isEmpty)
    }

    // MARK: - What is said

    func test_announcements_andTheFullAlert_sayWhatHappened() {
        let rows: [(result: AddToSavedListResult, expected: String?, why: String)] = [
            (.added(listName: "Road trip"), "Added to Road trip", "an add is announced with the list's name"),
            (.created(listName: "Road trip"), "Added to Road trip", "a new playlist reads like an add"),
            (.alreadyThere(listName: "Road trip"), "Already in Road trip", "a press that changed nothing says so"),
            (.full(listName: "Road trip"), nil, "a full list is an alert, not an announcement"),
            (.failed(.tooManyLists), nil, "the 100-playlist limit is an alert, not an announcement"),
            (.failed(.notFound), nil, "a refused add says nothing"),
        ]
        for row in rows {
            XCTAssertEqual(AddToSavedListCopy.announcement(for: row.result), row.expected, row.why)
        }
        XCTAssertEqual(AddToSavedListCopy.fullTitle(listName: "Road trip"), "Road trip is full (500 items)")
        XCTAssertEqual(SavedListRules.maxItems, 500, "the alert's literal 500 follows the cap")
    }

    // MARK: - An episode's sheet item

    func test_sheetItem_forAnEpisode_needsALibraryAndAnAudioAddress() {
        let library = makeLibrary()
        let withAudio = Episode(guid: "guid-1", title: "Episode 1", audioUrl: "https://cdn.example/ep-1.mp3")
        let withoutAudio = Episode(guid: "guid-2", title: "Episode 2")

        XCTAssertEqual(SavedListSheetItem(episode: withAudio, library: library)?.draft.episodeUrl, "https://cdn.example/ep-1.mp3",
                       "an episode in a window that holds the library gets a sheet item")
        XCTAssertNil(SavedListSheetItem(episode: withAudio, library: nil),
                     "a window that holds no library (a Mac sheet nobody seeded) opens nothing")
        XCTAssertNil(SavedListSheetItem(episode: withoutAudio, library: library), "an episode with no audio address cannot be an item")
    }

    // MARK: - The words in the catalog

    /// The localization guard lets 'Add to Playlist' and 'Add to Playlist…' stand as two keys (the ellipsis marks the menu item that
    /// opens the sheet). This is what keeps them from drifting apart: the same words in every language, and the words the Playlists
    /// screen's empty-state sentence already uses for the action.
    func test_addToPlaylist_isOneTranslation_withAndWithoutTheEllipsis() throws {
        let catalog = LocalizationCatalogFixture.strings(in: try LocalizationCatalogFixture.load("YourPods/YourPods/Localizable.xcstrings"))
        func value(_ key: String, _ locale: String) -> String? {
            let localizations = (catalog[key] as? [String: Any])?["localizations"] as? [String: Any]
            let unit = (localizations?[locale] as? [String: Any])?["stringUnit"] as? [String: Any]
            return unit?["value"] as? String
        }
        XCTAssertNil(catalog["Playlist"], "the detail sheet has no Playlist tile, so its caption is not in the catalog")
        let words = ["de": "Zu Playlist hinzufügen", "es": "Añadir a lista de reproducción", "fr": "Ajouter à une playlist",
                     "it": "Aggiungi a playlist", "nl": "Voeg toe aan afspeellijst"]
        for (locale, expected) in words.sorted(by: { $0.key < $1.key }) {
            XCTAssertEqual(value("Add to Playlist", locale), expected, "\(locale): the action's words")
            XCTAssertEqual(value("Add to Playlist…", locale), expected + "…", "\(locale): the menu item is the same words plus the ellipsis")
            let emptyState = value("Add episodes from an episode's menu with Add to Playlist.", locale) ?? ""
            XCTAssertTrue(emptyState.contains(expected), "\(locale): the empty-state sentence names the action with these words")
        }
    }

    // MARK: - The row the full player is playing

    private func queueItem(id: String = "guid-1", startSec: Int? = nil, endSec: Int? = nil,
                           queueClip: QueueClip? = nil, audioUrl: String = "https://cdn.example/ep.mp3") -> QueueItem {
        QueueItem(id: id, title: "Episode", podcastTitle: "Show", audioUrl: audioUrl,
                  artworkUrl: "https://cdn.example/art.jpg", durationSeconds: 1800,
                  podcastUrl: "https://feed.example/rss", pubDate: nil, startSec: startSec, endSec: endSec, queueClip: queueClip)
    }

    /// A run plays as segment parts, so the player's current item names no clip. While a run owns the player the draft is the run's
    /// own moment or topic, from the run and source the player holds; otherwise it is the current item as an episode.
    func test_playing_draft_followsTheRunThatOwnsThePlayer() throws {
        let upperId = "ultra-moment:AB12CD34-0000-4000-8000-0000000000AA"
        let moment = try XCTUnwrap(QueueClip(id: upperId, title: "A moment", startSec: 100, endSec: 160, parts: nil, episodeGuid: "guid-1"))
        let run = try XCTUnwrap(UltraRun(queueClip: moment))
        let source = UltraRunSource(episodeGuid: "guid-1", podcastUrl: "https://feed.example/rss", audioUrl: "https://cdn.example/ep.mp3",
                                    episodeTitle: "Episode", podcastTitle: "Show", artworkUrl: "https://cdn.example/art.jpg", durationSeconds: 1800)
        let part = QueueItem.ultraPart(run: run, index: 0, source: source, localFile: nil)
        let episodeRow = queueItem()
        let segment = queueItem(id: "playback-segment:abc", startSec: 10, endSec: 70)
        XCTAssertTrue(part.isPlaylistSegment, "control: a run's part is a segment, and names no clip")
        XCTAssertNil(part.queueClip)

        let owned = SavedListItemDraft.playing(part, run: run, source: source, runOwnsPlayer: true, clipReadOnly: false)
        XCTAssertEqual(owned, SavedListItemDraft.clip(run, source: source), "a run that owns the player gives its clip")
        XCTAssertEqual(owned?.clip?.id, upperId.lowercased(), "with the id the server stores: lowercase")
        XCTAssertEqual(owned?.clip?.title, "A moment")
        XCTAssertEqual(owned?.episodeUrl, "https://cdn.example/ep.mp3", "and the source's episode")
        XCTAssertEqual(owned?.title, "Episode")

        let rows: [(item: QueueItem?, run: UltraRun?, source: UltraRunSource?, owns: Bool, expected: SavedListItemDraft?, why: String)] = [
            (episodeRow, nil, nil, false, SavedListItemDraft.episode(episodeRow), "an episode gives its episode"),
            (episodeRow, run, source, false, SavedListItemDraft.episode(episodeRow),
             "a run the player is not playing (stopped, or another episode) is not offered"),
            (segment, nil, nil, false, nil, "a segment with no run is neither an episode nor a clip"),
            (part, nil, nil, true, nil, "a run that owns the player but holds no run or source offers nothing"),
            (nil, nil, nil, false, nil, "nothing is playing"),
        ]
        for row in rows {
            XCTAssertEqual(SavedListItemDraft.playing(row.item, run: row.run, source: row.source, runOwnsPlayer: row.owns, clipReadOnly: false),
                           row.expected, row.why)
        }
        XCTAssertNotNil(SavedListItemDraft.episode(episodeRow), "control: the episode row does build a draft")
    }

    /// The player hands `playing` `clipReadOnly: !playerManager.canQueueClips`, the clip menu's own guard: while this device cannot queue
    /// clips (no Ultra, as on a showcase podcast's moment or topic, the sync contract, or the switch off) a clip's Add to Playlist is
    /// hidden, with no fallback to the whole episode. It fails closed and parses nothing. An ordinary episode is offered in every row.
    func test_playing_draft_offersAClip_onlyWhileClipsCanBeQueued_andAnEpisodeAlways() throws {
        let moment = try XCTUnwrap(QueueClip(id: "ultra-moment:3f1c0a52-0000-4000-8000-0000000000c1", title: "A moment", startSec: 100,
                                             endSec: 160, parts: nil, episodeGuid: "guid-1"))
        let run = try XCTUnwrap(UltraRun(queueClip: moment))
        let source = UltraRunSource(episodeGuid: "guid-1", podcastUrl: "https://feed.example/rss", audioUrl: "https://cdn.example/ep.mp3",
                                    episodeTitle: "Episode", podcastTitle: "Show", artworkUrl: "https://cdn.example/art.jpg", durationSeconds: 1800)
        let part = QueueItem.ultraPart(run: run, index: 0, source: source, localFile: nil)
        let episodeRow = queueItem()
        let rows: [(canQueueClips: Bool, playing: String, item: QueueItem, owns: Bool, expected: SavedListItemDraft?)] = [
            (true, "a clip", part, true, SavedListItemDraft.clip(run, source: source)),
            (false, "a clip", part, true, nil),
            (true, "an ordinary episode", episodeRow, false, SavedListItemDraft.episode(episodeRow)),
            (false, "an ordinary episode", episodeRow, false, SavedListItemDraft.episode(episodeRow)),
        ]
        for row in rows {
            XCTAssertEqual(SavedListItemDraft.playing(row.item, run: run, source: source, runOwnsPlayer: row.owns, clipReadOnly: !row.canQueueClips),
                           row.expected, "canQueueClips \(row.canQueueClips), playing \(row.playing)")
        }
        XCTAssertNotNil(SavedListItemDraft.episode(episodeRow), "control: the episode row does build a draft")
    }

    // MARK: - Where the action is offered (read from source)

    private static let hosts = ["Views/AllRecentEpisodesView.swift", "Views/LibraryEpisodeListView.swift",
                                "Views/PodcastDetailView.swift", "Views/DownloadsView.swift",
                                "Views/Home/EpisodePreviewSection.swift"]

    /// A file under YourPods/YourPods, read from disk.
    private func appSource(_ relative: String) throws -> String {
        try String(contentsOf: SourceScanning.repoRoot().appendingPathComponent("YourPods/YourPods/\(relative)"), encoding: .utf8)
    }

    /// Code with its string literals kept (comments blanked) and whitespace removed.
    private func squeezed(_ relative: String) throws -> String {
        String(SourceScanning.masked(try appSource(relative), keepStrings: true)).filter { !$0.isWhitespace }
    }

    func test_episodeMenuAction_addToPlaylist_isHandledByAllFiveHosts() throws {
        for path in Self.hosts {
            let text = String(SourceScanning.prepared(try appSource(path)))      // comments blanked
            guard let arm = text.range(of: "case .addToPlaylist:") else { XCTFail("\(path): no .addToPlaylist arm"); continue }
            // The arm is one statement: its first line, which may sit under the `case` line.
            let rest = text[arm.upperBound...].drop(while: \.isWhitespace)
            let body = String(rest.prefix(while: { $0 != "\n" })).trimmingCharacters(in: .whitespaces)
            XCTAssertNotEqual(body, "break", "\(path): the menu item and the VoiceOver action both arrive as .addToPlaylist")
            XCTAssertTrue(body.contains("SavedListSheetItem(episode: episode, library: savedListLibrary)"),
                          "\(path): the arm builds the sheet's item from the episode and the library it read, so a window with no library does nothing (\(body))")
            let flat = text.filter { !$0.isWhitespace }
            XCTAssertTrue(flat.contains("@Environment(\\.savedListLibrary)privatevarsavedListLibrary"), "\(path): reads the optional key in its own scope")
            XCTAssertTrue(flat.contains(".sheet(item:$savedListSheetItem)"), "\(path): presents the sheet")
            XCTAssertTrue(flat.contains("AddToSavedListSheet(draft:item.draft)"), "\(path): the sheet takes the item's draft")
            XCTAssertTrue(flat.contains(".environment(\\.savedListLibrary,savedListLibrary)"),
                          "\(path): a Mac sheet is a window that inherits no custom key, so the presenter seeds it")
        }
    }

    func test_episodeRow_sendsAddToPlaylist_fromItsMenuAndItsVoiceOverAction() throws {
        let row = try squeezed("Views/EpisodeRow.swift")

        XCTAssertTrue(row.contains("caseplay,playNext,addToQueue,removeFromQueue,"), "control: the enum is where the scan expects it")
        XCTAssertTrue(row.contains("addToPlaylist"), "the case exists")
        XCTAssertTrue(row.contains(#"Button{onMenuAction(.addToPlaylist)}label:{Label("AddtoPlaylist…",systemImage:"text.badge.plus")}"#),
                      "the ⋯ menu item")
        XCTAssertTrue(row.contains(#".accessibilityAction(named:"AddtoPlaylist"){onMenuAction(.addToPlaylist)}"#),
                      "the VoiceOver action, named for the same words")
    }

    /// No seventh tile (seven squeezed "Play Next" to a truncation on every iPhone); the item lives in the sheet's Share menu, after
    /// the Markdown export, as in the full player.
    func test_detailSheet_offersAddToPlaylist_inTheShareMenu_notAsATile_withoutDismissing() throws {
        let sheet = try squeezed("Views/EpisodeDetailSheet.swift")
        let export = try XCTUnwrap(sheet.range(of: "exportSheetItem=EpisodeSheetItem(episode:episode)}label:{Label(EpisodeExportCopy.shareMenuTitle"),
                                   "control: the Share menu's export item")
        let tile = try XCTUnwrap(sheet.range(of: #"Image(systemName:"square.and.arrow.up")"#), "control: the Share tile's label")
        let item = try XCTUnwrap(sheet.range(of: #"Label("AddtoPlaylist…",systemImage:"text.badge.plus")"#), "the Share menu's item")
        XCTAssertLessThan(export.lowerBound, item.lowerBound, "it comes after the export")
        XCTAssertLessThan(item.lowerBound, tile.lowerBound, "inside the menu, before the tile that labels it")

        let region = String(sheet[export.upperBound..<tile.lowerBound])
        XCTAssertTrue(region.contains("ifsavedListLibrary!=nil{"), "drawn only while the library is held")
        XCTAssertTrue(region.contains("SavedListSheetItem(episode:episode,library:savedListLibrary)"))
        XCTAssertFalse(region.contains("dismiss()"), "the sheet opens over the detail sheet; it does not close it first")
        XCTAssertTrue(region.contains(#".accessibilityLabel("AddtoPlaylist")"#), "VoiceOver reads the full words")
        XCTAssertTrue(sheet.contains(".sheet(item:$savedListSheetItem)"))
        XCTAssertTrue(sheet.contains(".environment(\\.savedListLibrary,savedListLibrary)"))

        XCTAssertFalse(sheet.contains(#"title:"Playlist""#), "no Playlist tile")
        let queue = try XCTUnwrap(sheet.range(of: #"ActionButton(title:"Queue",icon:"text.append"){"#), "control: the Queue tile")
        let download = try XCTUnwrap(sheet.range(of: "DownloadActionButton(isDownloaded:"), "control: the Download tile")
        XCTAssertFalse(sheet[queue.upperBound..<download.lowerBound].contains("ActionButton("), "the action row is back to its tiles: nothing between Queue and Download")
    }

    func test_fullPlayer_shareMenu_offersAddToPlaylist_forTheRowItIsPlaying() throws {
        let player = try squeezed("Views/PlayerView.swift")
        let menu = try XCTUnwrap(player.range(of: "privatevarshareMenu:someView{"), "the share menu")
        let rest = player[menu.upperBound...]
        let body = String(rest[..<(rest.range(of: "privatefuncplayerContent(")?.lowerBound ?? rest.endIndex)])

        XCTAssertTrue(body.contains("SavedListItemDraft.playing(item,run:ultraRun?.run,source:ultraRun?.source,runOwnsPlayer:runOwnsPlayer,clipReadOnly:!playerManager.canQueueClips)"),
                      "the draft is the run's clip while a run owns the player, else the current item, and no clip while clips can't be queued")
        XCTAssertTrue(body.contains(#"Label("AddtoPlaylist…",systemImage:"text.badge.plus")"#))
        XCTAssertTrue(player.contains(".sheet(item:$savedListSheetItem)"))
        XCTAssertTrue(player.contains(".environment(\\.savedListLibrary,savedListLibrary)"))
    }

    /// The share menu's read-only rule is the clip menu's own guard, `canQueueClips`: the player asks the store nothing, so a showcase list
    /// that empties mid-run cannot reopen the item, and a playback tick parses no feed address.
    private static let storeConsults = ["ultraStore", "isShowcase", "mayShowResults", "UltraFeedKey"]

    private static func storeConsults(in text: String) -> [String] { storeConsults.filter { text.contains($0) } }

    func test_fullPlayer_shareMenu_asksTheStoreNothing() throws {
        let player = try squeezed("Views/PlayerView.swift")
        let menu = try XCTUnwrap(player.range(of: "privatevarshareMenu:someView{"), "the share menu")
        let rest = player[menu.upperBound...]
        let body = String(rest[..<(rest.range(of: "privatefuncplayerContent(")?.lowerBound ?? rest.endIndex)])

        XCTAssertTrue(body.contains("clipReadOnly:!playerManager.canQueueClips"), "control: the menu's rule is canQueueClips")
        XCTAssertEqual(Self.storeConsults(in: body), [], "the share menu consults the store")
        XCTAssertFalse(player.contains("runIsShowcaseReadOnly"), "the showcase-list mark is gone from the player")
        // Planted negative: the same check flags a share menu that asks the store's showcase list.
        XCTAssertEqual(Self.storeConsults(in: "clipReadOnly:ultraStore?.isShowcase(feedUrl:url)==true&&ultraStore?.mayShowResults==true"),
                       ["ultraStore", "isShowcase", "mayShowResults"], "planted: a store consult is flagged")
    }

    func test_ultraClipQueueMenu_offersAddToPlaylist_withTheRunItQueues() throws {
        let menu = try squeezed("Views/Ultra/UltraClipQueueMenu.swift")

        XCTAssertTrue(menu.contains("playerManager.addClipToUpNext(run,source:source,playNext:playNext)"),
                      "control: this is the run and source the menu queues")
        XCTAssertTrue(menu.contains("SavedListItemDraft.clip(run,source:source)"), "the draft is built from the same run and source")
        XCTAssertEqual(menu.components(separatedBy: ".clip(").count - 1, 1, "and from nothing else")
        XCTAssertTrue(menu.contains(#"Label("AddtoPlaylist…",systemImage:"text.badge.plus")"#), "the third menu item")
        XCTAssertTrue(menu.contains(#"Button("AddtoPlaylist"){"#), "and its VoiceOver action")
        XCTAssertTrue(menu.contains(".sheet(item:$savedListSheet)"))
        XCTAssertTrue(menu.contains(".environment(\\.savedListLibrary,savedListLibrary)"))
    }

    // MARK: - The long-press menus (read from source)

    /// The braces that follow the first `anchor` in `relative`: code with its string literals kept, whitespace removed.
    private func bracesAfter(_ anchor: String, in relative: String) throws -> String {
        let text = SourceScanning.prepared(try appSource(relative), keepStrings: true)
        let at = try XCTUnwrap(SourceScanning.indices(of: anchor, in: text).first, "\(relative): no `\(anchor)`")
        let open = try XCTUnwrap(text[at...].firstIndex(of: "{"), "\(relative): no brace after `\(anchor)`")
        let close = try XCTUnwrap(SourceScanning.matching(text, open: open), "\(relative): the brace after `\(anchor)` never closes")
        return String(text[open...close]).filter { !$0.isWhitespace }
    }

    /// Every long-press menu that offers Add to Queue for an episode browsed outside Up Next also offers Add to Playlist, drawn
    /// only while the library is held, and opening the sheet the host already has (or, where it had none, the one pattern the five
    /// hosts use). Up Next's own rows are not among them.
    func test_longPressEpisodeMenus_offerAddToPlaylist() throws {
        // `ownsSheet` is false for the one row that asks its host to present (`test_downloadedRecordRow_asksItsHosts_…`).
        typealias Host = (path: String, menu: String, gate: String, action: String, item: String?, ownsSheet: Bool, why: String)
        let hosts: [Host] = [
            ("Views/PodcastDetailView.swift", "private func contextMenuItems(", "ifsavedListLibrary!=nil{", "onMenuAction(.addToPlaylist)", nil, true,
             "the episode page's long-press sends the action its ⋯ menu sends, to the sheet the page already holds"),
            ("Views/Home/RecentlyUpdatedSection.swift", ".contextMenu {", "ifsavedListLibrary!=nil{", "onAddToPlaylist",
             "SavedListSheetItem(episode:episode,library:savedListLibrary)", true, "a Recently Updated card"),
            ("Views/Components/DownloadedRecordRow.swift", ".contextMenu {", "ifletonAddToPlaylist{", "onAddToPlaylist", nil, false,
             "a not-subscribed download"),
            ("Views/PodcastSearchView.swift", ".contextMenu {", "ifsavedListLibrary!=nil{",
             "addToPlaylist(episode,audioUrl:audioUrl)", "SavedListSheetItem(queueItem:item,library:savedListLibrary)", true,
             "a search preview's episode"),
        ]
        let label = #"Label("AddtoPlaylist…",systemImage:"text.badge.plus")"#
        let queueLabel = #"Label("AddtoQueue",systemImage:"text.append")"#
        for host in hosts {
            let menu = try bracesAfter(host.menu, in: host.path)
            if let item = menu.range(of: label) {
                guard let queue = menu.range(of: queueLabel) else { XCTFail("\(host.path): control: the menu offers Add to Queue"); continue }
                XCTAssertLessThan(queue.lowerBound, item.lowerBound, "\(host.path): it follows Add to Queue, as in the ⋯ menu")
            } else {
                XCTFail("\(host.path): the long-press menu has no Add to Playlist… (\(host.why))")
            }
            XCTAssertTrue(menu.contains(host.gate), "\(host.path): drawn only while there is a library to add to (\(host.gate))")
            XCTAssertTrue(menu.contains(host.action), "\(host.path): the item sends \(host.action)")

            guard host.ownsSheet else { continue }
            let file = try squeezed(host.path)
            XCTAssertEqual(file.components(separatedBy: "AddToSavedListSheet(").count - 1, 1,
                           "\(host.path): one Add to Playlist sheet, not a second one beside the host's own")
            XCTAssertTrue(file.contains(".sheet(item:$savedListSheetItem)"), "\(host.path): presents the sheet")
            XCTAssertTrue(file.contains("AddToSavedListSheet(draft:item.draft)"), "\(host.path): the sheet takes the item's draft")
            XCTAssertTrue(file.contains(".environment(\\.savedListLibrary,savedListLibrary)"), "\(host.path): seeds the library into the sheet")
            if let built = host.item {
                XCTAssertTrue(file.contains(built), "\(host.path): the item is built from the row and the library the host read (\(built))")
            }
        }
        XCTAssertFalse(try squeezed("Views/QueueView.swift").contains("AddtoPlaylist"), "Up Next's own rows do not offer it")
    }

    /// A downloaded row asks its screen, as it does for Details (`onDetails`). The row holds no sheet, no library read
    /// and no seed of its own; both screens that host it (Downloads, Home) already hold all three and set their one `savedListSheetItem`
    /// from the row's `QueueItem`, passing nil, which hides the item, when they hold no library.
    func test_downloadedRecordRow_asksItsHosts_andHoldsNoSheetOfItsOwn() throws {
        let row = try squeezed("Views/Components/DownloadedRecordRow.swift")
        XCTAssertFalse(row.contains("AddToSavedListSheet("), "the row presents nothing: its host does")
        XCTAssertFalse(row.contains("savedListSheetItem"), "the row keeps no sheet state")
        XCTAssertFalse(row.contains("savedListLibrary"), "the row reads and seeds no library: the host's nil gate is what hides the item")
        XCTAssertTrue(row.contains("varonAddToPlaylist:((QueueItem)->Void)?"), "the app-wired row takes the callback, in the style of onDetails")

        for path in ["Views/DownloadsView.swift", "Views/Home/EpisodePreviewSection.swift"] {
            let host = try squeezed(path)
            XCTAssertTrue(host.contains("DownloadedRecordListRow(record:record,onAddToPlaylist:savedListLibrary==nil?nil:{"),
                          "\(path): passes the callback, nil while it holds no library")
            XCTAssertTrue(host.contains("savedListSheetItem=SavedListSheetItem(queueItem:item,library:savedListLibrary)"),
                          "\(path): the callback sets the host's own sheet item from the row's queue item")
            XCTAssertEqual(host.components(separatedBy: "AddToSavedListSheet(").count - 1, 1, "\(path): still one sheet, the host's")
        }
    }

    /// Where the host's other long-press items have a VoiceOver action, Add to Playlist has one too, shown while the library is held.
    func test_longPressEpisodeMenus_haveTheVoiceOverAction_whereTheirSiblingsDo() throws {
        for path in ["Views/Home/RecentlyUpdatedSection.swift", "Views/Components/DownloadedRecordRow.swift"] {
            let file = try squeezed(path)
            XCTAssertTrue(file.contains(#"Button("AddtoPlaylist",action:onAddToPlaylist)"#), "\(path): the VoiceOver action, named for the same words")
        }
    }

    func test_theSheet_readsOnlyTheLibraryKeyAndDismiss() throws {
        let sheet = try appSource("Views/SavedLists/AddToSavedListSheet.swift")
        let reads = String(SourceScanning.masked(sheet, keepStrings: true))
            .components(separatedBy: "@Environment(").dropFirst()
            .map { String($0.prefix(while: { $0 != ")" })) }

        XCTAssertEqual(Set(reads), ["\\.savedListLibrary", "\\.dismiss"],
                       "a required @Environment(Manager.self) read would make MacSheetEnvironmentSweepTests demand it at every presenter")
    }
}
