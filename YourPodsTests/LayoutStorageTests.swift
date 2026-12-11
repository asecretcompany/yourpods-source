import XCTest
@testable import YourPods

/// Local persistence for the three layout arrays. Reconciliation runs on read
/// AND on write, so no path — not a corrupt store, not a hand-edited defaults
/// plist, not a future sync — can leave an array that violates the rules.
final class LayoutStorageTests: XCTestCase {

    private var suiteName: String!
    private var defaults: UserDefaults!

    override func setUp() {
        super.setUp()
        suiteName = "LayoutStorageTests.\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suiteName)
    }

    override func tearDown() {
        defaults.removePersistentDomain(forName: suiteName)
        super.tearDown()
    }

    private func manager() -> SettingsManager { SettingsManager(defaults: defaults) }

    // MARK: - Migration: a fresh store yields today's app

    func test_homeSectionsLayout_defaultsToTheSeed() {
        XCTAssertEqual(manager().homeSectionsLayout, LayoutCatalog.homeSections)
    }

    func test_navItemsLayout_defaultsToTheSeed() {
        XCTAssertEqual(manager().navItemsLayout, LayoutCatalog.navItems)
    }

    /// Today's Home shows Refresh & Sync and Add Podcast, in that order.
    func test_quickActionsLayout_defaultsToTodaysTwoButtons() {
        let visible = manager().quickActionsLayout.filter(\.visible).map(\.type)
        XCTAssertEqual(visible, ["refreshSync", "addPodcast"])
    }

    // MARK: - Persistence

    func test_homeSectionsLayout_persists() {
        let m = manager()
        var layout = m.homeSectionsLayout
        layout.reverse()
        m.homeSectionsLayout = layout
        XCTAssertEqual(manager().homeSectionsLayout, layout)
    }

    func test_navItemsLayout_persistsVisibilityChanges() {
        let m = manager()
        var layout = m.navItemsLayout
        let index = try! XCTUnwrap(layout.firstIndex { $0.type == "notes" })
        layout[index].visible = true
        m.navItemsLayout = layout
        XCTAssertEqual(manager().navItemsLayout.first { $0.type == "notes" }?.visible, true)
    }

    // MARK: - Reconciliation on read

    /// A store written by an older build lacks the newer entries. They append at
    /// their registered default without disturbing what the user chose.
    func test_read_appendsEntriesMissingFromAnOlderStore() throws {
        let partial = [LayoutItem("recentlyUpdated", visible: true), LayoutItem("quickActions", visible: false)]
        defaults.set(try JSONEncoder().encode(partial), forKey: "homeSectionsLayout")
        let result = manager().homeSectionsLayout
        XCTAssertEqual(result.prefix(2).map(\.type), ["recentlyUpdated", "quickActions"],
                       "the stored prefix keeps its order")
        XCTAssertEqual(result.first { $0.type == "quickActions" }?.visible, false,
                       "the user's choice survives the append")
        XCTAssertEqual(Set(result.map(\.id)), Set(LayoutCatalog.homeSections.map(\.id)))
    }

    /// An entry from a newer client survives a full read/write cycle through
    /// this build. This is the pass-through guarantee, exercised end to end.
    func test_read_preservesAnUnknownEntry() throws {
        var stored = LayoutCatalog.homeSections
        stored.insert(LayoutItem("sponsorBanner", visible: true, param: "x"), at: 1)
        defaults.set(try JSONEncoder().encode(stored), forKey: "homeSectionsLayout")

        let m = manager()
        XCTAssertEqual(m.homeSectionsLayout, stored, "read must not drop or move it")

        // Round-trip it back out unchanged, as a sync push would.
        m.homeSectionsLayout = m.homeSectionsLayout
        XCTAssertEqual(manager().homeSectionsLayout, stored, "write must not drop it either")
    }

    /// `settings` is coerced visible on read even if the store says otherwise —
    /// a user with no Settings tab has no way back to the editor.
    func test_read_coercesSettingsVisible() throws {
        let hidden = LayoutCatalog.navItems.map {
            $0.type == "settings" ? LayoutItem("settings", visible: false) : $0
        }
        defaults.set(try JSONEncoder().encode(hidden), forKey: "navItemsLayout")
        XCTAssertEqual(manager().navItemsLayout.first { $0.type == "settings" }?.visible, true)
    }

    /// …and on write, so a caller cannot persist the stranding state either.
    ///
    /// Asserts against the raw persisted bytes, not a fresh `manager()` read:
    /// the getter reconciles independently, so reading back through it would
    /// mask a write that failed to coerce the pin before persisting. (Verified:
    /// the naive version — reading through `manager().navItemsLayout` — passed
    /// even with the write-side `pinned:` argument replaced by `[]`.)
    func test_write_coercesSettingsVisible() throws {
        let m = manager()
        m.navItemsLayout = m.navItemsLayout.map {
            $0.type == "settings" ? LayoutItem("settings", visible: false) : $0
        }
        let data = try XCTUnwrap(defaults.data(forKey: "navItemsLayout"))
        let stored = try JSONDecoder().decode([LayoutItem].self, from: data)
        XCTAssertEqual(stored.first { $0.type == "settings" }?.visible, true)
    }

    /// The pin survives a write. A rogue or older client can persist a hidden
    /// `settings`; reading it back must still yield a visible Settings tab,
    /// because Settings is the only route back to the editor that hid it.
    ///
    /// Asserts against the raw persisted bytes rather than `s.navItemsLayout`
    /// after the write: the getter reconciles independently (rule 4 again on
    /// read), so re-reading through the property would mask a write-side bug
    /// that fails to apply the pin before persisting. That was verified: this
    /// test, written the naive way, passed even with `writeLayout`'s `pinned:`
    /// argument replaced by `[]`.
    func test_navItemsLayout_coercesSettingsVisible_onReadAndOnWrite() throws {
        let s = SettingsManager(defaults: defaults)
        s.navItemsLayout = LayoutCatalog.navItems.map {
            LayoutItem($0.type, visible: $0.type == TabDestination.pinned.rawValue ? false : $0.visible, param: $0.param)
        }
        let data = try XCTUnwrap(defaults.data(forKey: "navItemsLayout"))
        let stored = try JSONDecoder().decode([LayoutItem].self, from: data)
        let settings = stored.first { $0.type == TabDestination.pinned.rawValue }
        XCTAssertEqual(settings?.visible, true, "the pin must survive a write, not only a read")
    }

    /// A group section survives storage with no UUID validation at any point.
    func test_read_keepsAGroupSectionWithAnUnresolvableUUID() throws {
        var stored = LayoutCatalog.homeSections
        stored.append(LayoutItem("group", visible: true, param: "deleted-on-another-device"))
        defaults.set(try JSONEncoder().encode(stored), forKey: "homeSectionsLayout")
        XCTAssertTrue(manager().homeSectionsLayout.contains { $0.param == "deleted-on-another-device" })
    }

    // MARK: - EDGE: one bad element must not wipe the layout

    /// `JSONDecoder().decode([LayoutItem].self)` is all-or-nothing: a single
    /// element this build cannot decode used to throw, and the whole array fell
    /// back to the seed — every customization the user made, silently reset,
    /// because of one entry a newer client wrote. Preserve the element instead.
    func test_read_preservesAnUndecodableElement_ratherThanResettingEverything() throws {
        let json = """
        [{"type":"recentlyUpdated","visible":false,"param":""},\
        {"type":"webOnly","visible":"yes","param":""},\
        {"type":"quickActions","visible":true,"param":""}]
        """
        defaults.set(Data(json.utf8), forKey: "homeSectionsLayout")

        let m = manager()
        let read = m.homeSectionsLayout
        XCTAssertEqual(read.first?.type, "recentlyUpdated")
        XCTAssertEqual(read.first?.visible, false,
                       "the user's own choice must survive an unrelated element it cannot read")
        XCTAssertEqual(read.count, LayoutCatalog.homeSections.count + 1,
                       "the undecodable element is kept, not dropped, and the catalog appends around it")

        // Round-trip it back out, as an edit or a sync push would.
        m.homeSectionsLayout = read
        XCTAssertEqual(manager().homeSectionsLayout, read, "write must not drop it either")
    }

    /// The same for an element that is not even an object.
    func test_read_preservesANonObjectElement() throws {
        let json = """
        [{"type":"recentlyUpdated","visible":true,"param":""},"garbage"]
        """
        defaults.set(Data(json.utf8), forKey: "homeSectionsLayout")
        let read = manager().homeSectionsLayout
        XCTAssertEqual(read.count, LayoutCatalog.homeSections.count + 1)
    }

    // MARK: - EDGE: unreadable stores

    /// Corrupt JSON falls back to the seed rather than trapping or returning
    /// an empty Home. The app is invisible during background playback; a crash
    /// here means the user discovers a dead screen.
    func test_read_fallsBackToSeed_whenStoredDataIsCorrupt() {
        defaults.set(Data("not json".utf8), forKey: "homeSectionsLayout")
        XCTAssertEqual(manager().homeSectionsLayout, LayoutCatalog.homeSections)
    }

    /// EDGE: an empty stored array is valid JSON and means "everything was
    /// removed" — but rule 2 refills it from the catalog, so Home is never blank.
    func test_read_refillsAnEmptyStoredArray() throws {
        defaults.set(try JSONEncoder().encode([LayoutItem]()), forKey: "homeSectionsLayout")
        XCTAssertEqual(manager().homeSectionsLayout, LayoutCatalog.homeSections)
    }

    /// EDGE: a stored value of the wrong type (a String where Data belongs)
    /// must not trap.
    func test_read_fallsBackToSeed_whenStoredValueIsNotData() {
        defaults.set("nonsense", forKey: "navItemsLayout")
        XCTAssertEqual(manager().navItemsLayout, LayoutCatalog.navItems)
    }

    // MARK: - Scenario: an edit round-trips exactly

    func test_reorderThenReadBack_isStable() {
        let m = manager()
        var layout = m.homeSectionsLayout
        let moved = layout.remove(at: 4)
        layout.insert(moved, at: 0)
        m.homeSectionsLayout = layout

        let read = manager().homeSectionsLayout
        XCTAssertEqual(read, layout)
        XCTAssertEqual(read.count, LayoutCatalog.homeSections.count, "reordering must not add or drop entries")
    }
}
