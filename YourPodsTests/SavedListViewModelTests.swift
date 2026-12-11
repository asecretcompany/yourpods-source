import SwiftUI
import XCTest
@testable import YourPods

/// The pure decisions behind the Playlists screens (`SavedListRow.swift`): which rows can play, what a row is called,
/// how long a topic or moment runs, and the caption under a playlist. No view, store or clock.
final class SavedListViewModelTests: XCTestCase {

    // MARK: - Fixtures

    private let momentId = "ultra-moment:00000000-0000-4000-8000-000000000001"
    private let topicId = "ultra-topic:00000000-0000-4000-8000-000000000002"

    /// A row of `kind`, with the flags a test sets. A clip kind carries a clip unless `clip` says otherwise.
    private func item(kind: String = "episode", locked: Bool = false, refused: Bool = false,
                      clip: SavedListClip? = nil, title: String = "Episode title") -> SavedListItem {
        SavedListItem(id: UUID().uuidString.lowercased(), kind: kind, podcastUrl: "https://feed.example/rss",
                      episodeUrl: "https://cdn.example/ep.mp3", episodeGuid: "guid", title: title,
                      podcastTitle: "Show", artUrl: "https://cdn.example/art.jpg", clip: clip, locked: locked,
                      refused: refused)
    }

    private func moment(title: String = "A moment", start: Int = 100, end: Int = 160) -> SavedListClip {
        SavedListClip(id: momentId, title: title, startSec: start, endSec: end, parts: nil)
    }

    /// 754–1201 and 6020–6262, with a gap between them: the parts add up to 689 s, the outer span is 5,508 s.
    private func topic(title: String = "A topic") -> SavedListClip {
        SavedListClip(id: topicId, title: title, startSec: 754, endSec: 6262,
                      parts: [QueueClipPart(startSec: 754, endSec: 1201), QueueClipPart(startSec: 6020, endSec: 6262)])
    }

    /// A topic with the given parts, for the rows whose parts are broken (the outer bounds are fine).
    private func topicWith(parts: [QueueClipPart]?) -> SavedListClip {
        SavedListClip(id: topicId, title: "A topic", startSec: 754, endSec: 6262, parts: parts)
    }

    private func list(uploadBlocked: Bool = false, bases: [String: SavedListBase] = [:]) -> SavedList {
        SavedList(id: UUID().uuidString.lowercased(), name: "Road trip", namedAt: Date(timeIntervalSinceReferenceDate: 1),
                  createdAt: Date(timeIntervalSinceReferenceDate: 1), items: [], bases: bases, deletedLocally: false,
                  needsReread: false, uploadBlocked: uploadBlocked)
    }

    private func base() -> SavedListBase {
        SavedListBase(version: 3, name: "Road trip", itemIds: [], appliedAt: Date(timeIntervalSinceReferenceDate: 2))
    }

    // MARK: - SavedListItemState

    func test_itemState_table() {
        typealias Row = (item: SavedListItem, canQueueClips: Bool, expected: SavedListItemState, why: String)
        let rows: [Row] = [
            (item(), false, .playable, "a plain episode plays, whatever the clip switch says"),
            (item(), true, .playable, "a plain episode plays"),
            (item(kind: "moment", clip: moment()), true, .playable, "a moment plays when this device can queue clips"),
            (item(kind: "topic", clip: topic()), true, .playable, "a topic plays when this device can queue clips"),
            (item(kind: "moment", clip: moment()), false, .unavailable(.needsUltra),
             "a moment is unavailable while canQueueClips is false, though the server did not lock it"),
            (item(kind: "topic", clip: topic()), false, .unavailable(.needsUltra), "so is a topic"),
            (item(kind: "topic", locked: true, clip: topic()), true, .unavailable(.needsUltra),
             "the server's lock wins over a device that could queue clips"),
            (item(locked: true), true, .unavailable(.needsUltra), "a locked row is unavailable, whatever its kind"),
            (item(refused: true), true, .unavailable(.notAvailable), "a refused row never plays"),
            (item(kind: "playlist"), true, .unavailable(.cannotPlay), "a kind from a later server is kept and never played"),
            (item(kind: "moment", clip: nil), true, .unavailable(.cannotPlay), "a clip kind with no clip has nothing to play"),
            (item(kind: "topic", locked: true, refused: true, clip: topic()), true, .unavailable(.notAvailable),
             "refused outranks locked: Ultra would not bring a refused row back"),
            (item(kind: "playlist", locked: true), true, .unavailable(.cannotPlay),
             "an unknown kind outranks locked: Ultra would not make it playable"),
            // A clip whose run cannot be built is a row Up Next calls "cannot play", so it is greyed here too.
            (item(kind: "moment", clip: moment(start: 160, end: 160)), true, .unavailable(.cannotPlay),
             "a moment with an empty range has no run"),
            (item(kind: "moment", clip: moment(start: 200, end: 100)), true, .unavailable(.cannotPlay),
             "a moment whose range runs backwards has no run"),
            (item(kind: "topic", clip: topicWith(parts: [QueueClipPart(startSec: 6020, endSec: 6262), QueueClipPart(startSec: 754, endSec: 1201)])),
             true, .unavailable(.cannotPlay), "a topic whose parts are out of order has no run"),
            (item(kind: "topic", clip: topicWith(parts: [])), true, .unavailable(.cannotPlay), "a topic with no parts has no run"),
            (item(kind: "topic", clip: topicWith(parts: nil)), true, .unavailable(.cannotPlay), "a topic with parts missing has no run"),
            (item(kind: "moment", clip: moment(start: 0, end: 0)), false, .unavailable(.needsUltra),
             "without Ultra the reason shown is Ultra: a row the server locked can read 0 to 0 until Ultra returns its range"),
            (item(kind: "moment", locked: true, clip: moment(start: 0, end: 0)), true, .unavailable(.needsUltra),
             "a locked row with an unreadable range is still the lock"),
            (item(kind: "moment", refused: true, clip: moment(start: 0, end: 0)), true, .unavailable(.notAvailable),
             "refused still outranks everything"),
        ]
        for row in rows {
            XCTAssertEqual(SavedListItemState.of(row.item, canQueueClips: row.canQueueClips), row.expected, row.why)
        }
    }

    // MARK: - savedListRunLength

    func test_runLength_topicSumsParts_momentIsItsRange() {
        XCTAssertEqual(savedListRunLength(item(kind: "topic", clip: topic())), 689,
                       "a topic runs its parts (447 + 242), never endSec - startSec (5,508)")
        XCTAssertEqual(savedListRunLength(item(kind: "moment", clip: moment(start: 100, end: 160))), 60,
                       "a moment is its own range")
        XCTAssertNil(savedListRunLength(item()), "an episode has no run")
        XCTAssertNil(savedListRunLength(item(kind: "moment", clip: moment(start: 160, end: 160))),
                     "a clip whose range cannot play has no length")
    }

    // MARK: - savedListRowTitle

    func test_rowTitle_clipUsesClipTitle() {
        XCTAssertEqual(savedListRowTitle(item(kind: "topic", clip: topic(title: "The big idea"), title: "Episode title")),
                       "The big idea")
        XCTAssertEqual(savedListRowTitle(item(kind: "moment", clip: moment(title: "A laugh"), title: "Episode title")),
                       "A laugh")
        XCTAssertEqual(savedListRowTitle(item(title: "Episode title")), "Episode title", "an episode keeps its own title")
        XCTAssertEqual(savedListRowTitle(item(kind: "moment", clip: moment(title: ""), title: "Episode title")),
                       "Episode title", "a clip with no title of its own reads as its episode")
    }

    // MARK: - savedListCaption

    func test_caption_table() {
        typealias Row = (list: SavedList, account: String?, platform: SyncChoiceDevice, expected: SavedListCaption?, why: String)
        let rows: [Row] = [
            (list(uploadBlocked: true), "me@example.com", .iPhone, .notSynced, "a list over the server's cap says so"),
            (list(uploadBlocked: true, bases: ["me@example.com": base()]), "me@example.com", .iPhone, .notSynced,
             "the cap notice outranks a base"),
            (list(), "me@example.com", .iPhone, .savedOn(.iPhone), "a list with no base for the account is only on this iPhone"),
            (list(), "me@example.com", .iPad, .savedOn(.iPad), "an iPad names itself"),
            (list(), "me@example.com", .mac, .savedOn(.mac), "a Mac names itself"),
            (list(), nil, .iPhone, .savedOn(.iPhone), "with no account nothing syncs, so a list is only here"),
            (list(bases: ["me@example.com": base()]), "me@example.com", .iPhone, nil,
             "a list with a base for the current account has no caption"),
            (list(bases: ["me@example.com": base()]), "me@example.com", .mac, nil, "on any device"),
            (list(bases: ["other@example.com": base()]), "me@example.com", .iPad, .savedOn(.iPad),
             "another account's base says nothing about this account"),
            (list(bases: ["me@example.com": base()]), nil, .iPhone, .savedOn(.iPhone),
             "a base for an account that is not signed in does not count"),
        ]
        for row in rows {
            XCTAssertEqual(savedListCaption(row.list, account: row.account, platform: row.platform), row.expected, row.why)
        }
    }

    // MARK: - Delete from the detail screen (read from source)

    /// The braces that follow the first `anchor` in the detail screen: code with its string literals kept, whitespace removed.
    private func detailBraces(after anchor: String) throws -> String {
        let url = SourceScanning.repoRoot().appendingPathComponent("YourPods/YourPods/Views/SavedLists/SavedListDetailView.swift")
        let text = SourceScanning.prepared(try String(contentsOf: url, encoding: .utf8), keepStrings: true)
        let at = try XCTUnwrap(SourceScanning.indices(of: anchor, in: text).first, "SavedListDetailView.swift: no `\(anchor)`")
        let open = try XCTUnwrap(text[at...].firstIndex(of: "{"), "no brace after `\(anchor)`")
        let close = try XCTUnwrap(SourceScanning.matching(text, open: open), "the brace after `\(anchor)` never closes")
        return String(text[open...close]).filter { !$0.isWhitespace }
    }

    /// The screen closes once when its playlist goes. Delete used to call `dismiss()` itself and then again from
    /// `.onChange(of: list == nil)`, and the second one closed the Playlists sheet that held the screen. The `.onChange` stays (it
    /// also covers a delete that arrives from a sync), so the button does the deleting and leaves the closing to it.
    func test_deleteFromTheDetailScreen_closesOnce_throughOnChangeOnly() throws {
        let delete = try detailBraces(after: #"Button("Delete", role: .destructive)"#)
        XCTAssertTrue(delete.contains("library?.delete(listId)"), "control: this is the Delete action that removes the playlist")
        XCTAssertFalse(delete.contains("dismiss()"), "the Delete action does not close the screen itself: the .onChange below does")

        let gone = try detailBraces(after: ".onChange(of: list == nil)")
        XCTAssertTrue(gone.contains("dismiss()"), "a playlist that goes (deleted here, or purged by a sync) closes the screen once")
    }

    // MARK: - The header's Play and Add to Up Next

    /// The header's Play and Add to Up Next are a plain `VStack` of two full-width buttons. `ViewThatFits` over a custom
    /// `Layout` never stacked on iOS 27: the Layout answered any finite proposal, so it always "fit" and a label wrapped to
    /// three lines or was clipped. Read from source (comments blanked, strings kept): the header holds the stack over the one
    /// builder, each label fills the row and may wrap, and the file has no `ViewThatFits` and no `Layout` conformance anywhere.
    func test_header_stacksPlayAndAddToUpNext_withoutACustomLayout() throws {
        let url = SourceScanning.repoRoot().appendingPathComponent("YourPods/YourPods/Views/SavedLists/SavedListDetailView.swift")
        let source = String(SourceScanning.masked(try String(contentsOf: url, encoding: .utf8), keepStrings: true))
        let compact = source.filter { !$0.isWhitespace }

        let header = try detailBraces(after: "private func headerSection(")
        XCTAssertTrue(header.contains("VStack(spacing:8){queueButtons(canRun:canRun)}"),
                      "the header stacks the two buttons in a plain VStack over the one builder")
        XCTAssertFalse(header.contains("HStack"), "the buttons are never side by side")

        let buttons = try detailBraces(after: "private func queueButtons(canRun: Bool)")
        XCTAssertEqual(buttons.components(separatedBy: ".frame(maxWidth:.infinity)").count - 1, 2,
                       "each label fills the row, so each button is as wide as the row")
        XCTAssertFalse(buttons.contains("lineLimit"), "a long label wraps: it is never cut to one line")

        XCTAssertFalse(compact.contains("ViewThatFits"), "no ViewThatFits: it chose the side-by-side row on every size")
        XCTAssertFalse(compact.contains("placeSubviews"), "no custom layout implementation")
        let conformance = try NSRegularExpression(pattern: #"[:,]\s*Layout\b"#)
        XCTAssertEqual(conformance.numberOfMatches(in: source, range: NSRange(source.startIndex..., in: source)), 0,
                       "the file declares no Layout conformance")
    }

    // MARK: - The Mac keyboard reaches a playable row

    /// On the Mac, Delete and ⌥↑ / ⌥↓ (`SavedListRowKeyboard`) fire only on a focused row. A locked row is a Button, which
    /// takes focus; a playable row draws no Button, so on the Mac it gets its own focus target, Button-like
    /// (`.focusable(interactions: .activate)`: keyboard navigation only, never on a click), with no tap action added. Read from
    /// source, because a Mac-hosted test cannot press keys: the target is in the no-Button arm only, in a macOS-only arm, inside
    /// the one VoiceOver element and the keyboard modifier. Pressing the keys on a real Mac stays owed.
    func test_aRowWithNoButton_isAFocusTargetOnTheMac_soItsKeysCanFire() throws {
        let url = SourceScanning.repoRoot().appendingPathComponent("YourPods/YourPods/Views/SavedLists/SavedListRow.swift")
        let text = SourceScanning.masked(try String(contentsOf: url, encoding: .utf8), keepStrings: true)
        let row = try XCTUnwrap(SourceScanning.indices(of: "struct SavedListItemRow", in: text).first, "no SavedListItemRow")
        let bodyAt = try XCTUnwrap(SourceScanning.indices(of: "var body: some View", in: text).first { $0 > row }, "no row body")
        let open = try XCTUnwrap(text[bodyAt...].firstIndex(of: "{"), "no brace after the row's body")
        let close = try XCTUnwrap(SourceScanning.matching(text, open: open), "the row's body never closes")
        let body = String(text[open...close]).filter { !$0.isWhitespace }

        XCTAssertTrue(body.contains("}else{content#ifos(macOS).focusable(interactions:.activate)#endif}"),
                      "the arm with no Button is a Button-like focus target, on the Mac only")
        XCTAssertEqual(body.components(separatedBy: ".focusable(").count - 1, 1,
                       "only that arm: a locked row's Button already takes focus, and a second target would be a second Tab stop")
        let focus = try XCTUnwrap(body.range(of: ".focusable(")?.lowerBound)
        let element = try XCTUnwrap(body.range(of: ".accessibilityElement(children:.ignore)")?.lowerBound, "one VoiceOver element")
        let keys = try XCTUnwrap(body.range(of: "#ifos(macOS).modifier(SavedListRowKeyboard(")?.lowerBound, "the Mac keys")
        XCTAssertLessThan(focus, element, "the focus target sits inside the one VoiceOver element, which ignores its children")
        XCTAssertLessThan(focus, keys, "the keyboard modifier wraps the focus target, so a key on the focused row reaches it")
        XCTAssertFalse(body.contains(".onTapGesture"), "no tap-to-play is added")
    }

    // MARK: - Library's Playlists button

    /// Playlists is the sixth tab in the seed order, so on iPhone it ships under "Not Shown in This Tab Bar". Without a way in from
    /// Library, a listener who adds episodes to a playlist cannot find it again. Library's toolbar opens it the way it opens
    /// Downloads, through `NavigationState.go(to:)`, which presents the screen modally while its tab is hidden. The button reuses the
    /// "Playlists" key, and VoiceOver reads "Playlists".
    @MainActor
    func test_library_offersAPlaylistsButton_thatPresentsModallyWhenTheTabIsHidden() throws {
        let hidden = NavigationState()
        hidden.visibleDestinations = [.home, .library, .upNext, .addPodcasts, .settings]
        hidden.selectedTab = .library
        hidden.switchToLists()
        XCTAssertEqual(hidden.modalDestination, .lists, "a hidden Playlists tab is presented modally")
        XCTAssertEqual(hidden.selectedTab, .library, "the visible tab does not change under the sheet")

        let shown = NavigationState()
        shown.visibleDestinations = [.home, .library, .lists, .upNext, .settings]
        shown.switchToLists()
        XCTAssertEqual(shown.selectedTab, .lists, "a visible Playlists tab is selected")
        XCTAssertNil(shown.modalDestination)

        let url = SourceScanning.repoRoot().appendingPathComponent("YourPods/YourPods/Views/LibraryView.swift")
        let library = String(SourceScanning.masked(try String(contentsOf: url, encoding: .utf8), keepStrings: true))
            .filter { !$0.isWhitespace }
        XCTAssertTrue(library.contains(#"Button{navigationState.switchToLists()}label:{Label("Playlists",systemImage:"music.note.list")}"#),
                      "Library's toolbar has a Playlists button that opens the screen")
        XCTAssertTrue(library.contains(#".accessibilityLabel("Playlists")"#), "VoiceOver reads it as Playlists")
    }
}
