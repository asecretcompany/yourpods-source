import XCTest
@testable import YourPods

/// The Ultra nav entry is dark: `ultra` is a stored,
/// ordered, synced layout entry, and a *renderable* one only for an account whose
/// session answered `ultra: true`. Every case here runs through the pure
/// `NavLayout` / `TabBarLayoutSettingsView` functions with an explicit
/// `RenderContext`, so what is pinned is that the gate lives in the list, not in
/// a view: an entry that cannot be drawn must never cost a tab slot, appear as an
/// editor row, or be written back as `visible: false`.
@MainActor
final class UltraNavGateTests: XCTestCase {

    // MARK: - Fixtures

    private let off = NavLayout.RenderContext(ultra: false)
    private let on = NavLayout.RenderContext(ultra: true)

    private let todaysFive: [TabDestination] = [.home, .library, .upNext, .addPodcasts, .settings]

    /// `navItems` of the server's `layout-seeds.json` fixture: the canonical order, with the fixture's `ios` column as `visible`
    /// (that platform's default visibility), transcribed by hand here (the catalog
    /// test reads the fixture itself). The `ultra` row's `ios` value is prescribed by web,
    /// not read from iOS; seeding it visible follows the
    /// prescription. The `lists` row is prescribed the same way.
    /// The gate tests run over this literal, not over
    /// `LayoutCatalog.navItems`, so they pin the gate whatever the catalog holds;
    /// `test_theCatalogSeed_...` ties the two together.
    private let agreedSeed: [LayoutItem] = [
        LayoutItem("home", visible: true),
        LayoutItem("library", visible: true),
        LayoutItem("upNext", visible: true),
        LayoutItem("playlists", visible: true),
        LayoutItem("addPodcasts", visible: true),
        LayoutItem("notes", visible: false),
        LayoutItem("stats", visible: true),
        LayoutItem("downloads", visible: false),
        LayoutItem("settings", visible: true),
        LayoutItem("history", visible: false),
        LayoutItem("player", visible: false),
        LayoutItem("favorites", visible: false),
        LayoutItem("ultra", visible: true),
        LayoutItem("lists", visible: true)
    ]

    private func layout(_ pairs: [(String, Bool)]) -> [LayoutItem] {
        pairs.map { LayoutItem($0.0, visible: $0.1) }
    }

    // MARK: - Source helpers

    private static func source(_ relative: String) throws -> String {
        let root = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()   // YourPodsTests
            .deletingLastPathComponent()   // repo root
        return try String(contentsOf: root.appendingPathComponent(relative), encoding: .utf8)
    }

    // MARK: - The entry predicate

    /// Characterisation of `UltraEntryPoint`: it passes as soon as it is
    /// written, because the symbol already exists. It is here because the spec
    /// pins the predicate beside the gate it feeds.
    func test_entryPoint_isVisible_onlyWithAProClientAndTheAdvisory() {
        let table: [(client: Bool, advisory: Bool, expected: Bool)] = [
            (false, false, false), (true, false, false), (false, true, false), (true, true, true)
        ]
        for row in table {
            XCTAssertEqual(UltraEntryPoint.isVisible(hasUltraAPI: row.client, ultraAdvisory: row.advisory),
                           row.expected, "hasUltraAPI \(row.client), ultraAdvisory \(row.advisory)")
        }
    }

    // MARK: - isRenderable

    func test_isRenderable_gatesOnlyUltra() {
        for destination in TabDestination.allCases {
            XCTAssertTrue(NavLayout.isRenderable(destination, in: on), "\(destination.rawValue), flag on")
            XCTAssertEqual(NavLayout.isRenderable(destination, in: off), destination != .ultra,
                           "\(destination.rawValue), flag off")
        }
    }

    /// `lists` draws for every account: no add-on gates it, so the render context never reads it.
    func test_lists_isRenderableForEveryAccount() throws {
        let lists = try XCTUnwrap(TabDestination(rawValue: "lists"), "the lists case must exist")
        for context in [off, on] {
            XCTAssertTrue(NavLayout.isRenderable(lists, in: context), "ultra: \(context.ultra)")
        }
        let stored = layout([("home", true), ("lists", false), ("settings", true)])
        for context in [off, on] {
            XCTAssertEqual(NavLayout.renderable(stored, context: context), [.home, lists, .settings],
                           "renderable ignores visibility, and lists keeps its place, ultra: \(context.ultra)")
        }
    }

    func test_renderable_dropsUltraOnlyWhenTheFlagIsOff() {
        let stored = layout([("home", true), ("ultra", false), ("library", true)])
        XCTAssertEqual(NavLayout.renderable(stored, context: off), [.home, .library])
        XCTAssertEqual(NavLayout.renderable(stored, context: on), [.home, .ultra, .library],
                       "renderable ignores visibility, and ultra keeps its place in layout order")
    }

    // MARK: - Table: (flag, cap) over the agreed seed

    private struct GateCase {
        let name: String
        let ultra: Bool
        let cap: Int?
        let visible: [TabDestination]
        let overflow: [TabDestination]
    }

    func test_visibleTabsAndOverflow_overTheAgreedSeed_byFlagAndCap() {
        let table: [GateCase] = [
            GateCase(name: "flag off, iPhone: lists, drawn for everyone, is the sixth and lands in the overflow", ultra: false,
                 cap: NavLayout.phoneCap, visible: todaysFive, overflow: [.lists]),
            GateCase(name: "flag off, uncapped: lists is drawn last", ultra: false, cap: nil,
                 visible: todaysFive + [.lists], overflow: []),
            GateCase(name: "flag on, iPhone: the sixth and seventh drawable land in the overflow, in layout order", ultra: true,
                 cap: NavLayout.phoneCap, visible: todaysFive, overflow: [.ultra, .lists]),
            GateCase(name: "flag on, uncapped: ultra then lists, drawn last", ultra: true, cap: nil,
                 visible: todaysFive + [.ultra, .lists], overflow: [])
        ]
        for row in table {
            let context = NavLayout.RenderContext(ultra: row.ultra)
            XCTAssertEqual(NavLayout.visibleTabs(from: agreedSeed, capped: row.cap, context: context),
                           row.visible, "visibleTabs: \(row.name)")
            XCTAssertEqual(NavLayout.overflow(from: agreedSeed, capped: row.cap, context: context),
                           row.overflow, "overflow: \(row.name)")
        }
    }

    /// The hazard: an entry that is stored but cannot be drawn
    /// must not take a slot from a real tab, even when it sorts first.
    func test_ultraThatCannotBeDrawn_neverTakesATabSlot_evenWhenItSortsFirst() {
        let stored = layout([("ultra", true), ("home", true), ("library", true), ("upNext", true),
                             ("addPodcasts", true), ("settings", true)])

        XCTAssertEqual(NavLayout.visibleTabs(from: stored, capped: NavLayout.phoneCap, context: off), todaysFive)
        XCTAssertTrue(NavLayout.overflow(from: stored, capped: NavLayout.phoneCap, context: off).isEmpty)
        XCTAssertFalse(RenderedTabs.initialDestinations(from: stored, context: off).contains(.ultra),
                       "on iPhone and on iPad alike")

        // Positive control: with the flag on it is a real first tab, and the cap
        // pushes `addPodcasts` out (settings is swapped into the last slot).
        XCTAssertEqual(NavLayout.visibleTabs(from: stored, capped: NavLayout.phoneCap, context: on),
                       [.ultra, .home, .library, .upNext, .settings])
        XCTAssertEqual(NavLayout.overflow(from: stored, capped: NavLayout.phoneCap, context: on), [.addPodcasts])
    }

    // MARK: - The editor

    func test_rows_includeTheUltraRowOnlyWhenTheFlagIsOn() {
        let withoutFlag = TabBarLayoutSettingsView.rows(layout: agreedSeed, context: off)
        let withFlag = TabBarLayoutSettingsView.rows(layout: agreedSeed, context: on)

        XCTAssertFalse(withoutFlag.contains { $0.item.type == "ultra" })
        let ultraRow = withFlag.first { $0.item.type == "ultra" }
        XCTAssertEqual(ultraRow?.item, LayoutItem("ultra", visible: true))
        XCTAssertEqual(ultraRow?.systemImage, "sparkles")
        XCTAssertEqual(ultraRow?.isPinned, false)
        XCTAssertEqual(withoutFlag.map(\.id), withFlag.filter { $0.item.type != "ultra" }.map(\.id),
                       "the flag adds the one row and changes nothing else")
        XCTAssertEqual(withoutFlag.last?.item, LayoutItem("lists", visible: true),
                       "lists is offered to every account, as the last row an account without Ultra sees")
    }

    func test_overflowRows_listUltraOnIPhoneOnlyWhenTheFlagIsOn() {
        XCTAssertEqual(TabBarLayoutSettingsView.overflowRows(layout: agreedSeed, capped: NavLayout.phoneCap,
                                                             context: on).map(\.item.type), ["ultra", "lists"])
        XCTAssertEqual(TabBarLayoutSettingsView.overflowRows(layout: agreedSeed, capped: NavLayout.phoneCap,
                                                             context: off).map(\.item.type), ["lists"],
                       "lists is drawn for everyone, so it is the one overflow row without Ultra")
        XCTAssertTrue(TabBarLayoutSettingsView.overflowRows(layout: agreedSeed, capped: nil,
                                                            context: on).isEmpty,
                      "uncapped, nothing overflows")
    }

    /// The compiler forces a `context:` at every call, not its value: a literal
    /// `true` or `false` would compile. The editor must take it from the store's flag.
    func test_tabBarEditor_buildsItsRenderContextFromTheStoresFlag() throws {
        let source = try Self.source("YourPods/YourPods/Views/Settings/TabBarLayoutSettingsView.swift")
        XCTAssertTrue(source.contains(#"@Environment(\.ultraStore) private var ultraStore"#),
                      "the editor reads the optional key")
        XCTAssertFalse(source.contains("@Environment(UltraStore.self)"),
                       "a missing manager traps in a macOS sheet window; the key reads nil instead")
        XCTAssertTrue(source.contains("NavLayout.RenderContext(ultra: ultraStore?.isEnabled ?? false)"))
        XCTAssertFalse(source.contains("RenderContext(ultra: true)"))
    }

    // MARK: - The app never writes visible:false for a lacking add-on

    /// `visible` is user intent only. With the flag off the editor
    /// does not list the row, so no edit it can make reaches the entry.
    func test_editing_withTheFlagOff_leavesTheUltraEntryByteIdentical() throws {
        let ultraIndex = try XCTUnwrap(agreedSeed.firstIndex { $0.type == "ultra" })
        let rows = TabBarLayoutSettingsView.rows(layout: agreedSeed, context: off)

        // Moving the first editable row to the very end is the move that would
        // displace ultra if its row were editable.
        let moved = LayoutEditorModel.move(agreedSeed, editableRowIDs: rows.map(\.id),
                                           from: IndexSet(integer: 0), to: rows.count)
        let toggled = LayoutEditorModel.setVisible(agreedSeed, id: "notes#", visible: true)

        XCTAssertNotEqual(moved, agreedSeed, "positive control: the move reordered something")
        XCTAssertEqual(zip(agreedSeed, toggled).filter { $0.0 != $0.1 }.count, 1,
                       "positive control: the toggle changed exactly one entry")

        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let original = try encoder.encode(agreedSeed[ultraIndex])
        for (name, result) in [("move", moved), ("toggle", toggled)] {
            XCTAssertEqual(result.count, agreedSeed.count, "\(name) kept every entry")
            XCTAssertEqual(result[ultraIndex], agreedSeed[ultraIndex], "\(name) kept ultra at its index")
            let encoded = try encoder.encode(result[ultraIndex])
            XCTAssertEqual(encoded, original, "\(name) left the ultra entry byte-identical")
        }
    }

    // MARK: - Scenario: the flag flips while the app is running

    /// The Ultra 402 or a sign-out drops the entry while it may be the selected
    /// tab. `ContentView` republishes the list; `publish` must defer the move
    /// (the 26.9 tab-bar crash), not apply it inside the observing pass.
    func test_flagFlippingOff_whileUltraIsSelected_defersTheMoveToTheFirstTab() {
        let nav = NavigationState(startPage: "home",
                                  visible: NavLayout.visibleTabs(from: agreedSeed, capped: nil, context: on))
        nav.go(to: .ultra)
        XCTAssertEqual(nav.selectedTab, .ultra, "positive control: a drawn entry is switched to")
        XCTAssertNil(nav.modalDestination)

        nav.publish(visibleDestinations: NavLayout.visibleTabs(from: agreedSeed, capped: nil, context: off))

        XCTAssertEqual(nav.selectedTab, .ultra, "the move is decided in this pass and applied in a later one")
        XCTAssertEqual(nav.pendingSelection, .home)
        nav.applyPendingSelection()
        XCTAssertEqual(nav.selectedTab, .home)
    }

    /// On an iPhone with the default layout the entry is the sixth drawable, so a
    /// request for it is presented modally, never a tab switch.
    func test_ultraThatOnlyFitsTheOverflow_isPresentedModally() {
        let nav = NavigationState(startPage: "home",
                                  visible: NavLayout.visibleTabs(from: agreedSeed, capped: NavLayout.phoneCap,
                                                                 context: on))
        nav.go(to: .ultra)

        XCTAssertEqual(nav.modalDestination, .ultra)
        XCTAssertEqual(nav.selectedTab, .home, "the visible tab must not change under the sheet")
    }

    // MARK: - ContentView and the cold seed (source scans)

    /// The brace-matched block after `marker`, or nil when the marker or its block
    /// is absent. A fixed-length window would also read a neighbouring modifier.
    private static func block(after marker: String, in source: String) -> String? {
        guard let found = source.range(of: marker),
              let open = source[found.upperBound...].firstIndex(of: "{") else { return nil }
        var depth = 0
        var index = open
        while index < source.endIndex {
            if source[index] == "{" { depth += 1 }
            if source[index] == "}" {
                depth -= 1
                if depth == 0 { return String(source[open...index]) }
            }
            index = source.index(after: index)
        }
        return nil
    }

    /// `UltraDarkGuardTests` scans for these same strings: change them
    /// together or not at all.
    func test_contentView_buildsItsRenderContextFromTheStoresFlag() throws {
        let source = try Self.source("YourPods/YourPods/Views/ContentView.swift")
        XCTAssertTrue(source.contains(#"@Environment(\.ultraStore) private var ultraStore"#),
                      "ContentView reads the optional key")
        XCTAssertFalse(source.contains("@Environment(UltraStore.self)"),
                       "a missing manager traps in a macOS sheet window; the key reads nil instead")
        XCTAssertTrue(source.contains("NavLayout.RenderContext(ultra: ultraStore?.isEnabled ?? false)"),
                      "the live context comes from the store's flag")
        XCTAssertFalse(source.contains("RenderContext(ultra: true)"))
        XCTAssertFalse(source.contains("NavLayout.RenderContext(ultra: false)"),
                       "the cold seed is the only place that passes a constant, and it lives in YourPodsApp")
    }

    func test_contentView_republishesTheVisibleTabs_whenTheFlagFlips() throws {
        let source = try Self.source("YourPods/YourPods/Views/ContentView.swift")
        let handler = try XCTUnwrap(Self.block(after: ".onChange(of: ultraStore?.isEnabled)", in: source),
                                    "ContentView must observe ultraStore?.isEnabled, the sibling of its navItemsLayout observer")
        XCTAssertTrue(handler.contains("navigationState.publish(visibleDestinations: visibleTabs)"),
                      "the entry appears when /auth/session answers and vanishes on the Ultra 402 or sign-out")
    }

    /// Pin: the exhaustive switch in `tabContent(for:)` forced this arm in the
    /// first cycle. Both presenters route through it.
    func test_contentView_drawsTheUltraPageForTheUltraDestination() throws {
        let source = try Self.source("YourPods/YourPods/Views/ContentView.swift")
        XCTAssertNotNil(source.range(of: #"case \.ultra:\s+UltraPageView\(\)"#, options: .regularExpression))
    }

    /// Pin: the Playlists screen is the `lists` destination's content. Both presenters (the tab and the Mac hidden-destination
    /// sheet) route through `tabContent(for:)`, and the sheet seeds `\.savedListLibrary` (`SavedListLibrarySeedTests`).
    func test_contentView_drawsThePlaylistsScreenForTheListsDestination() throws {
        let source = try Self.source("YourPods/YourPods/Views/ContentView.swift")
        XCTAssertNotNil(source.range(of: #"case \.lists:\s+SavedListsView\(\)"#, options: .regularExpression))
    }

    /// A notice's Open reaches the Ultra page the way every other entry does: `go(to: .ultra)`, which `NavigationRoute` turns into a tab
    /// switch or, when the layout hides the tab, a modal presentation. The banner sets no selection of its own, so it can neither dead-end on
    /// a hidden tab nor select a tab that is not drawn.
    func test_aNoticesOpen_routesThroughGoToUltra() throws {
        let banner = String(SourceScanning.masked(try Self.source("YourPods/YourPods/Views/Ultra/UltraNoticeBanner.swift"))).filter { !$0.isWhitespace }
        XCTAssertEqual(banner.components(separatedBy: "navigationState.go(to:.ultra)").count - 1, 1, "Open goes to Ultra in one place")
        // The banner may READ `modalDestination` and `isFullPlayerPresented` (to hold its clock while a modal or the full player covers it); it never assigns either.
        for forbidden in ["selectedTab", "modalDestination=", "pendingSelection", "goClosingModal", "switchTo"] {
            XCTAssertFalse(banner.contains(forbidden), "the banner reaches a destination only through go(to:): `\(forbidden)`")
        }
        // The flag is read with `==`; an assignment (`=` not followed by another `=`) is the violation.
        XCTAssertNil(banner.range(of: #"isFullPlayerPresented=[^=]"#, options: .regularExpression), "the banner never assigns the full-player flag")
        XCTAssertNotNil(banner.range(of: "isFullPlayerPresented==true"), "and it does read it")
        // The routing it relies on: a destination the layout hides is presented, a visible one is selected.
        XCTAssertEqual(NavigationRoute.route(to: .ultra, visible: [.home, .ultra]), .switchTab(.ultra))
        XCTAssertEqual(NavigationRoute.route(to: .ultra, visible: [.home]), .presentModally(.ultra))
    }

    /// Pin: the session flag is unpersisted, so a cold launch never
    /// draws Ultra; `ContentView` adds it once the session answers.
    func test_coldSeed_passesTheFlagOffContext() throws {
        let source = try Self.source("YourPods/YourPods/YourPodsApp.swift")
        let marker = "let visibleAtLaunch ="
        let range = try XCTUnwrap(source.range(of: marker), "YourPodsApp no longer seeds NavigationState from visibleAtLaunch")
        let statement = String(source[range.upperBound...].prefix(220))
        XCTAssertTrue(statement.contains("RenderedTabs.initialDestinations("))
        XCTAssertTrue(statement.contains("NavLayout.RenderContext(ultra: false)"))
    }

    /// The scanner must be able to fail: a handler that does not publish, sitting
    /// beside one that does, must read as not publishing.
    func test_blockScanner_seesAHandlerThatDoesNotPublish() throws {
        let fixture = """
        .onChange(of: ultraStore?.isEnabled) { updateBadge() }
        .onChange(of: settingsManager.navItemsLayout) { navigationState.publish(visibleDestinations: visibleTabs) }
        """
        let handler = try XCTUnwrap(Self.block(after: ".onChange(of: ultraStore?.isEnabled)", in: fixture))
        XCTAssertEqual(handler, "{ updateBadge() }")
        XCTAssertNil(Self.block(after: ".onChange(of: somethingElse)", in: fixture))
    }

    // MARK: - The seed row and reconciliation

    func test_theCatalogSeed_isTheArrayTheGateTestsRunOver() {
        XCTAssertEqual(LayoutCatalog.navItems, agreedSeed)
        XCTAssertEqual(LayoutCatalog.navItems.firstIndex { $0.type == "ultra" }, 12,
                       "a tail append: every existing index stays byte-stable")
        XCTAssertEqual(LayoutCatalog.navItems.firstIndex { $0.type == "lists" }, 13,
                       "a tail append after ultra: every existing index stays byte-stable")
        XCTAssertEqual(LayoutCatalog.navItems.firstIndex { $0.type == "playlists" }, 3,
                       "the retired add-on's web-only row keeps its place")
    }

    func test_theRealSeed_drawsTodaysFive_withTheFlagOff_andTheRestInTheOverflowOnIPhone() {
        XCTAssertEqual(NavLayout.visibleTabs(from: LayoutCatalog.navItems, capped: NavLayout.phoneCap, context: off),
                       todaysFive)
        XCTAssertEqual(NavLayout.overflow(from: LayoutCatalog.navItems, capped: NavLayout.phoneCap, context: off),
                       [.lists], "lists is the sixth drawable for every account, reached through All Screens")
        XCTAssertEqual(NavLayout.overflow(from: LayoutCatalog.navItems, capped: NavLayout.phoneCap, context: on),
                       [.ultra, .lists])
        XCTAssertEqual(NavLayout.visibleTabs(from: LayoutCatalog.navItems, capped: nil, context: off),
                       todaysFive + [.lists], "a sidebar is uncapped: Playlists is in the Mac sidebar")
    }

    /// Reconciler rule 2: an array a 26.10.0 device stored has 12 rows. Reading it
    /// appends `ultra` and `lists` at their registered defaults, in place, with no migration code.
    func test_reconcileNavItems_appendsUltraVisible_toALayoutStoredBefore26_10_1() {
        let stored = Array(agreedSeed.dropLast(2))
        XCTAssertEqual(stored.count, 12, "positive control: the fixture really is the old array")
        XCTAssertEqual(LayoutReconciler.reconcileNavItems(stored), agreedSeed)
    }

    /// Reconciler rule 2 for `lists`: an array stored by a build that has `ultra` but not `lists` (13 rows) gets `lists`
    /// appended at the tail, visible, and nothing else moves.
    func test_storedLayoutWithoutLists_getsItAppendedAtTheTail() {
        let stored = Array(agreedSeed.dropLast())
        XCTAssertEqual(stored.count, 13, "positive control: the stored layout really lacks lists")
        XCTAssertFalse(stored.contains { $0.type == "lists" })
        let reconciled = LayoutReconciler.reconcileNavItems(stored)
        XCTAssertEqual(reconciled, stored + [LayoutItem("lists", visible: true)])
        XCTAssertEqual(reconciled, agreedSeed)
    }

    /// `visible` is user intent: a `lists` the user (or web) switched off survives a read untouched, and a layout the user
    /// reordered keeps its order, with `lists` appended after it.
    func test_reconcileNavItems_keepsAListsEntryTheUserOrWebHid_andAppendsAfterAReorder() {
        var hidden = agreedSeed
        hidden[13] = LayoutItem("lists", visible: false)
        XCTAssertEqual(LayoutReconciler.reconcileNavItems(hidden), hidden)

        let reordered = [agreedSeed[2]] + Array(agreedSeed[0..<2]) + Array(agreedSeed[3..<13])
        XCTAssertEqual(LayoutReconciler.reconcileNavItems(reordered), reordered + [LayoutItem("lists", visible: true)])
    }

    /// `visible` is user intent: a stored `ultra: false` (set on web, or by the user
    /// here) survives a read untouched.
    func test_reconcileNavItems_keepsAnUltraEntryTheUserOrWebHid() {
        var stored = agreedSeed
        stored[12] = LayoutItem("ultra", visible: false)
        XCTAssertEqual(LayoutReconciler.reconcileNavItems(stored), stored)
    }

    // MARK: - The tab title

    /// `String(localized:)` falls back to the `defaultValue`, so
    /// `NavLayoutTests.test_everyDestination_hasATitleAndIcon` passes without a
    /// catalog entry, and `LocalizedKeyCatalogGuardTests` scans `String(localized:)`
    /// sites, not `LocalizedStringResource(`. This is the check that the key exists.
    func test_tabUltraString_isUltraInEverySixLocales() throws {
        let catalog = try LocalizationCatalogFixture.load("YourPods/YourPods/Localizable.xcstrings")
        let entry = try XCTUnwrap(LocalizationCatalogFixture.strings(in: catalog)["tab.ultra"] as? [String: Any],
                                  "tab.ultra is missing from YourPods/YourPods/Localizable.xcstrings")
        let localizations = try XCTUnwrap(entry["localizations"] as? [String: Any])
        XCTAssertEqual(Set(localizations.keys), ["en", "de", "es", "fr", "it", "nl"])
        for (language, value) in localizations {
            let unit = (value as? [String: Any])?["stringUnit"] as? [String: Any]
            XCTAssertEqual(unit?["value"] as? String, "Ultra",
                           "tab.ultra in \(language): a product name, never translated")
        }
    }
}
