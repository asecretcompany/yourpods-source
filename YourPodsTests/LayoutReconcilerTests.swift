import XCTest
@testable import YourPods

/// The six normative reconciliation rules (per the layout design). These run on every
/// read — from disk and from the server — so a bug here corrupts the user's
/// layout on every device they own.
final class LayoutReconcilerTests: XCTestCase {

    private let catalog: [LayoutItem] = [
        LayoutItem("alpha", visible: true),
        LayoutItem("beta", visible: false),
        LayoutItem("filter", visible: false, param: "one"),
        LayoutItem("filter", visible: false, param: "two")
    ]

    // MARK: - Rule 1: unknown types survive verbatim, in position

    /// A newer client's section type must not be deleted by an older build —
    /// otherwise the first sync from an old device wipes it on every device.
    func test_unknownType_isPreserved() {
        let stored = [LayoutItem("alpha", visible: true), LayoutItem("fromTheFuture", visible: true)]
        let result = LayoutReconciler.reconcile(stored: stored, catalog: catalog)
        XCTAssertTrue(result.contains(LayoutItem("fromTheFuture", visible: true)))
    }

    /// Position, not just presence. An unknown type that survives but is shunted
    /// to the end silently reorders the other client's screen.
    func test_unknownType_keepsItsPosition() {
        let stored = [
            LayoutItem("alpha", visible: true),
            LayoutItem("fromTheFuture", visible: true),
            LayoutItem("beta", visible: true)
        ]
        let result = LayoutReconciler.reconcile(stored: stored, catalog: catalog)
        XCTAssertEqual(result.prefix(3).map(\.type), ["alpha", "fromTheFuture", "beta"])
    }

    /// A known type carrying an unrecognized param is the same case — one rule,
    /// not two. This is what lets either client add a filter without new code
    /// shipping in older builds first.
    func test_knownTypeWithUnknownParam_isPreservedInPosition() {
        let stored = [
            LayoutItem("filter", visible: true, param: "somethingNew"),
            LayoutItem("alpha", visible: true)
        ]
        let result = LayoutReconciler.reconcile(stored: stored, catalog: catalog)
        XCTAssertEqual(result.first, LayoutItem("filter", visible: true, param: "somethingNew"))
    }

    /// Visibility and param on an unknown entry are passed through untouched —
    /// "verbatim" means the whole record, not just the type string.
    func test_unknownEntry_isNotNormalized() {
        let stored = [LayoutItem("mystery", visible: false, param: "payload")]
        let result = LayoutReconciler.reconcile(stored: stored, catalog: catalog)
        XCTAssertEqual(result.first, LayoutItem("mystery", visible: false, param: "payload"))
    }

    // MARK: - Rule 2: missing catalog entries append with their registered default

    func test_missingEntries_areAppendedInCatalogOrder() {
        let stored = [LayoutItem("beta", visible: true)]
        let result = LayoutReconciler.reconcile(stored: stored, catalog: catalog)
        XCTAssertEqual(result.map(\.id), ["beta#", "alpha#", "filter#one", "filter#two"])
    }

    /// The unit is an ENTRY — (type, param, defaultVisible) — not a bare type.
    /// `filter/one` present must not suppress `filter/two`.
    func test_appendUnit_isTheEntry_notTheType() {
        let stored = [LayoutItem("filter", visible: true, param: "one")]
        let result = LayoutReconciler.reconcile(stored: stored, catalog: catalog)
        XCTAssertTrue(result.contains { $0.type == "filter" && $0.param == "two" },
                      "filter/two must append even though another filter entry is present")
    }

    func test_appendedEntries_carryTheirRegisteredDefaultVisibility() {
        let result = LayoutReconciler.reconcile(stored: [], catalog: catalog)
        XCTAssertEqual(result.first { $0.type == "alpha" }?.visible, true)
        XCTAssertEqual(result.first { $0.type == "beta" }?.visible, false)
    }

    /// An existing entry keeps the user's visibility; the catalog default applies
    /// only when appending.
    func test_existingEntries_keepUserVisibility() {
        let stored = [LayoutItem("alpha", visible: false)]
        let result = LayoutReconciler.reconcile(stored: stored, catalog: catalog)
        XCTAssertEqual(result.first { $0.type == "alpha" }?.visible, false)
    }

    /// `group` is exempt from rule 2: a literal reading would add a
    /// Home section for every group the user owns. The catalog is a PARAMETER,
    /// so this must be a property of the FUNCTION, not of today's catalog
    /// value — the old test passed against `return catalog`.
    func test_groupEntries_areNeverAppended_evenWhenTheCatalogCarriesThem() {
        let augmented = LayoutCatalog.homeSections + [
            LayoutItem("group", visible: false, param: "G1"),
            LayoutItem("group", visible: false, param: "G2")
        ]
        let result = LayoutReconciler.reconcile(stored: [], catalog: augmented)
        XCTAssertFalse(result.contains { $0.type == "group" },
                       "rule 2 must never append a group entry, even when the catalog carries one")
    }

    /// EDGE: the exemption is on APPEND only. A group the user already has must
    /// survive — rule 5 forbids pruning, because group deletion has no tombstone
    /// and "deleted elsewhere" is indistinguishable from "not yet synced to me".
    func test_storedGroupEntries_survive_evenThoughTheyAreNeverAppended() {
        let stored = [LayoutItem("group", visible: true, param: "G1")]
        let result = LayoutReconciler.reconcile(stored: stored, catalog: LayoutCatalog.homeSections)
        XCTAssertTrue(result.contains(LayoutItem("group", visible: true, param: "G1")),
                      "a stored group must be preserved; the exemption blocks appending, not keeping")
    }

    // MARK: - Rule 3: duplicates collapse to the first occurrence

    func test_duplicates_collapseToFirst() {
        let stored = [
            LayoutItem("alpha", visible: true),
            LayoutItem("alpha", visible: false)
        ]
        let result = LayoutReconciler.reconcile(stored: stored, catalog: catalog)
        XCTAssertEqual(result.filter { $0.type == "alpha" }.count, 1)
        XCTAssertEqual(result.first { $0.type == "alpha" }?.visible, true, "the FIRST occurrence wins")
    }

    /// Same type, different param, is not a duplicate.
    func test_sameTypeDifferentParam_isNotADuplicate() {
        let stored = [
            LayoutItem("filter", visible: true, param: "one"),
            LayoutItem("filter", visible: true, param: "two")
        ]
        let result = LayoutReconciler.reconcile(stored: stored, catalog: catalog)
        XCTAssertEqual(result.filter { $0.type == "filter" }.count, 2)
    }

    // MARK: - Rule 4: pinned entries are coerced visible

    func test_pinnedEntry_isCoercedVisible() {
        let stored = [LayoutItem("alpha", visible: false)]
        let result = LayoutReconciler.reconcile(stored: stored, catalog: catalog, pinned: ["alpha"])
        XCTAssertEqual(result.first { $0.type == "alpha" }?.visible, true,
                       "a rogue or older client must not be able to strand the user without Settings")
    }

    func test_pinnedEntry_isCoercedVisible_evenWhenAppended() {
        let result = LayoutReconciler.reconcile(stored: [], catalog: catalog, pinned: ["beta"])
        XCTAssertEqual(result.first { $0.type == "beta" }?.visible, true)
    }

    /// The bound entry point cannot forget the pin. This is the PAIRING test:
    /// both halves of rule 4 look right in isolation and only the wiring is
    /// wrong, so no test of the raw function catches it.
    func test_reconcileNavItems_coercesSettingsVisible_withoutTheCallerPassingPinned() {
        let result = LayoutReconciler.reconcileNavItems([LayoutItem("settings", visible: false)])
        let settings = result.first { $0.type == TabDestination.pinned.rawValue }
        XCTAssertEqual(settings?.visible, true,
                       "reconcileNavItems must bind the pin so no call site can omit it")
    }

    // MARK: - Rule 5: group references are never pruned

    /// Group deletion is a hard delete with no tombstone, so an unresolved UUID
    /// is indistinguishable from "not yet synced to me". Pruning it here means
    /// device B deletes a section device A just created — permanently, on both.
    /// Hiding is a render-time decision; the reconciler must never drop it.
    func test_groupSection_survivesReconcile_whateverItsUUID() {
        let stored = [LayoutItem("group", visible: true, param: "not-a-uuid-anyone-knows")]
        let result = LayoutReconciler.reconcile(stored: stored, catalog: LayoutCatalog.homeSections)
        XCTAssertTrue(result.contains { $0.type == "group" && $0.param == "not-a-uuid-anyone-knows" })
    }

    // MARK: - Rule 6: reconcile never expresses capacity

    /// The reconciler has no idea what platform it is on and must never gain one.
    /// Eleven visible nav entries reconcile to eleven visible nav entries.
    func test_reconcile_neverHidesAnythingForCapacity() {
        let stored = LayoutCatalog.navItems.map { LayoutItem($0.type, visible: true, param: $0.param) }
        let result = LayoutReconciler.reconcile(stored: stored, catalog: LayoutCatalog.navItems,
                                                pinned: [TabDestination.pinned.rawValue])
        XCTAssertEqual(result, stored)
    }

    // MARK: - Scenario: idempotence

    /// Reconciling twice must equal reconciling once. This runs on every read;
    /// a non-idempotent rule would drift the array a little on each launch.
    func test_reconcile_isIdempotent() {
        let stored = [
            LayoutItem("mystery", visible: true, param: "x"),
            LayoutItem("beta", visible: true),
            LayoutItem("beta", visible: false)
        ]
        let once = LayoutReconciler.reconcile(stored: stored, catalog: catalog, pinned: ["alpha"])
        let twice = LayoutReconciler.reconcile(stored: once, catalog: catalog, pinned: ["alpha"])
        XCTAssertEqual(once, twice)
        XCTAssertEqual(once.map(\.id), ["mystery#x", "beta#", "alpha#", "filter#one", "filter#two"],
                       "idempotence alone passes on an identity implementation — pin the content too")
    }

    func test_reconcile_ofTheCatalogItself_isTheCatalog() {
        XCTAssertEqual(LayoutReconciler.reconcile(stored: catalog, catalog: catalog), catalog)
    }
}
