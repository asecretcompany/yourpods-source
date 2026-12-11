import XCTest
@testable import YourPods

/// Layout sync. Every assertion here guards something that fails silently: a
/// layout that syncs when it should not, a remote layout that is never adopted,
/// or an unknown key quietly dropped on the way through.
final class SettingsSyncLayoutTests: XCTestCase {

    private var suiteName: String!
    private var defaults: UserDefaults!

    override func setUp() {
        super.setUp()
        suiteName = "SettingsSyncLayoutTests.\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suiteName)
    }

    override func tearDown() {
        defaults.removePersistentDomain(forName: suiteName)
        super.tearDown()
    }

    private func manager() -> SettingsManager { SettingsManager(defaults: defaults) }

    private func topShowsSource() throws -> String {
        let thisFile = URL(fileURLWithPath: #filePath)
        let repo = thisFile.deletingLastPathComponent().deletingLastPathComponent()
        let path = repo.appendingPathComponent("YourPods/YourPods/Views/TopShowsSection.swift")
        return try String(contentsOf: path, encoding: .utf8)
    }

    private func edited(_ layout: [LayoutItem]) -> [LayoutItem] {
        var out = layout
        out.swapAt(0, 1)
        return out
    }

    /// The layout document carried by a wire value, parsed back to its array
    /// form.
    ///
    /// The wire encoding is a JSON **string**, not a bare array — an array
    /// fails the whole settings decode on any build up to 26.8, taking every
    /// other synced setting down with it (see `LayoutWireEncodingTests`). So
    /// "preserved and re-emitted verbatim" below is a claim about the document,
    /// which is what the never-prune invariant is actually about; the bytes
    /// carrying it are an encoding detail these tests should not pin.
    private func document(in value: AnyCodableValue?,
                          file: StaticString = #filePath,
                          line: UInt = #line) throws -> AnyCodableValue {
        guard case .string(let json)? = value else {
            XCTFail("a layout must travel as a JSON string, got \(String(describing: value))",
                    file: file, line: line)
            return .null
        }
        let data = try XCTUnwrap(json.data(using: .utf8), file: file, line: line)
        return try JSONDecoder().decode(AnyCodableValue.self, from: data)
    }

    /// The document `layoutValue` emits for a layout.
    private func emittedDocument(_ layout: [LayoutItem],
                                 file: StaticString = #filePath,
                                 line: UInt = #line) throws -> AnyCodableValue {
        try document(in: SettingsManager.layoutValue(layout), file: file, line: line)
    }

    func test_topShowsVisibilityIsIndependentAndStaysOutOfProfileSync() {
        let settings = manager()
        let originalPayload = settings.asProfilePayload()
        XCTAssertTrue(settings.showTopShowsInSearch)
        XCTAssertFalse(settings.showTopShowsOnHome)

        settings.showTopShowsOnHome = true
        XCTAssertTrue(manager().showTopShowsInSearch)
        XCTAssertTrue(manager().showTopShowsOnHome)

        settings.showTopShowsInSearch = false
        XCTAssertFalse(manager().showTopShowsInSearch)
        XCTAssertTrue(manager().showTopShowsOnHome)
        XCTAssertEqual(manager().asProfilePayload(), originalPayload)

        settings.showTopShowsOnHome = false
        XCTAssertFalse(manager().showTopShowsInSearch)
        XCTAssertFalse(manager().showTopShowsOnHome)
    }

    func test_topShowsUsesTwoVerticalRowsForBothSurfacesAndKeepsChartLimits() throws {
        let source = try topShowsSource()

        XCTAssertTrue(source.contains("ScrollView(.horizontal)") && source.contains("GridRow {"),
                      "Top Shows should scroll horizontally with aligned rows")
        XCTAssertTrue(source.contains("ForEach(0..<2)") && source.contains("stride(from: row, to: shows.count, by: 2)"),
                      "Top Shows uses two rows with the highest-ranked shows in the first column")
        XCTAssertTrue(source.contains("chart.shows.prefix(surface.showLimit)"),
                      "the grid should respect each surface's item cap")
        XCTAssertTrue(source.contains("var showLimit: Int { self == .home ? 6 : 12 }"),
                      "the two-row change must retain Home's six and Add Podcasts' twelve ranked shows")
    }

    // MARK: - Wire shape

    func test_asProfilePayload_alwaysCarriesTheLayoutKeys() {
        let payload = manager().asProfilePayload()
        XCTAssertNotNil(payload["homeSections"],
                        "the key must be present for the merge to adopt a remote value, even when it is not pushed")
        XCTAssertNotNil(payload["navItems"])
    }

    func test_layoutEncodesAsAStringCarryingAnArrayOfObjects() throws {
        guard case .array(let items) = try document(in: manager().asProfilePayload()["homeSections"]) else {
            return XCTFail("the string must carry a JSON array")
        }
        XCTAssertEqual(items.count, LayoutCatalog.homeSections.count)
        guard case .object(let first)? = items.first else { return XCTFail("entries must encode as objects") }
        XCTAssertEqual(Set(first.keys), ["type", "visible", "param"])
    }

    func test_layoutValueRoundTrips() {
        let layout = edited(LayoutCatalog.homeSections)
        XCTAssertEqual(SettingsManager.layout(from: SettingsManager.layoutValue(layout)), layout)
    }

    func test_layoutDecodeRejectsNonArrays() {
        XCTAssertNil(SettingsManager.layout(from: .string("nope")))
        XCTAssertNil(SettingsManager.layout(from: nil))
        XCTAssertNil(SettingsManager.layout(from: .array([.string("not an object")])))
    }

    // MARK: - EDGE: malformed wire entries are preserved, never pruned

    /// The never-prune invariant is not only about *unknown types*. An entry
    /// this build cannot model at all still belongs to the client that wrote
    /// it, and dropping it deletes that client's section from every device the
    /// user owns on the very next push. The server stores whatever it is
    /// handed, so these payloads are representable.
    func test_wireEntryWithANonStringType_isPreservedAndReEmittedVerbatim() throws {
        let hostile: AnyCodableValue = .array([
            .object(["type": .string("recentlyUpdated"), "visible": .bool(true), "param": .string("")]),
            .object(["type": .int(7), "visible": .bool(true), "param": .string("")])
        ])
        let decoded = try XCTUnwrap(SettingsManager.layout(from: hostile))
        XCTAssertEqual(decoded.count, 2, "a malformed entry must be preserved, not skipped")
        XCTAssertEqual(try emittedDocument(decoded), hostile, "…and re-emitted unchanged")
    }

    func test_wireEntryWithANonBoolVisible_isPreservedAndReEmittedVerbatim() throws {
        let hostile: AnyCodableValue = .array([
            .object(["type": .string("recentlyUpdated"), "visible": .bool(true), "param": .string("")]),
            .object(["type": .string("webThing"), "visible": .string("yes"), "param": .string("")])
        ])
        let decoded = try XCTUnwrap(SettingsManager.layout(from: hostile))
        XCTAssertEqual(decoded.count, 2)
        XCTAssertEqual(try emittedDocument(decoded), hostile)
    }

    /// The sharpest form. Coercing a non-string `param` to `""` gave two
    /// DISTINCT foreign entries the same `(type, param)` identity, so
    /// reconciler rule 3 collapsed them into one — and the collapsed array is
    /// what gets written back to disk and pushed to the server.
    func test_twoEntriesWithNonStringParams_doNotCollapseIntoOne() throws {
        let hostile: AnyCodableValue = .array([
            .object(["type": .string("webThing"), "visible": .bool(true), "param": .int(1)]),
            .object(["type": .string("webThing"), "visible": .bool(true), "param": .int(2)])
        ])
        let decoded = try XCTUnwrap(SettingsManager.layout(from: hostile))
        XCTAssertEqual(Set(decoded.map(\.id)).count, 2, "distinct entries must keep distinct identities")

        let reconciled = LayoutReconciler.reconcileHomeSections(decoded)
        XCTAssertEqual(reconciled.count, decoded.count + LayoutCatalog.homeSections.count,
                       "rule 3 must not merge them, and rule 2 appends the catalog around them")
        XCTAssertEqual(try emittedDocument(decoded), hostile)
    }

    /// A malformed entry adopted from the server survives the write-back and is
    /// re-emitted unchanged in the next push — the full storage round trip, not
    /// just the decoder.
    func test_malformedRemoteEntrySurvivesAdoptAndReEmit() throws {
        let m = manager()
        var wire: [AnyCodableValue] = LayoutCatalog.homeSections.map {
            .object(["type": .string($0.type), "visible": .bool($0.visible), "param": .string($0.param)])
        }
        let malformed: AnyCodableValue = .object(["type": .string("webThing"), "visible": .int(1), "param": .string("x")])
        wire.insert(malformed, at: 2)
        _ = m.applyFromProfileConfirmingPush(
            ProProfileSettings(profileName: "p", payload: ["homeSections": .array(wire)], updatedAt: nil),
            profileName: "p")
        XCTAssertEqual(try document(in: m.asProfilePayload()["homeSections"]), .array(wire),
                       "adopted, persisted and re-emitted with the malformed entry in position")
    }

    /// …but an array that does not look like a layout at all is still refused.
    /// Refusing prunes nothing — the value is neither adopted nor re-pushed, so
    /// whatever the server holds is left exactly as it is.
    func test_anArrayThatIsNotALayoutIsStillRejected() {
        XCTAssertNil(SettingsManager.layout(from: .array([.string("a"), .int(2)])))
        XCTAssertNil(SettingsManager.layout(from: .array([.object(["colour": .string("red")])])))
    }

    // MARK: - A seeded layout is never pushed

    /// The whole point of the never-push-a-seed rule. With no server view, a device that has never
    /// been edited must push nothing for either layout key.
    func test_freshDevice_doesNotPushAnUneditedLayout() {
        let push = manager().applyFromProfileConfirmingPush(nil, profileName: "default")
        XCTAssertNil(push["homeSections"], "a seeded layout must not be transmitted")
        XCTAssertNil(push["navItems"])
    }

    /// …and neither does a fresh device that CAN see the server but finds no
    /// layout there. This is the trap: the obvious implementation seeds keys the
    /// server lacks, which is exactly a first-sync push.
    func test_freshDeviceWithAServerView_doesNotSeedTheLayoutKeys() {
        let push = manager().applyFromProfileConfirmingPush(
            ProProfileSettings(profileName: "default", payload: ["playbackSpeed": .double(1.0)], updatedAt: nil),
            profileName: "default")
        XCTAssertNil(push["homeSections"])
        XCTAssertNil(push["navItems"])
    }

    /// Once the user actually edits a list, it syncs normally.
    func test_anEditedLayoutIsPushed() {
        let m = manager()
        m.homeSectionsLayout = edited(m.homeSectionsLayout)
        let push = m.applyFromProfileConfirmingPush(nil, profileName: "default")
        XCTAssertNotNil(push["homeSections"], "a deliberate edit is real intent and should propagate")
        XCTAssertNil(push["navItems"], "editing Home must not transmit a nav layout the user never touched")
    }

    /// A user who edits a list and then restores it by hand must transmit the
    /// restore ONCE — the server is holding their edited array, and only a push
    /// replaces it — and then stop.
    ///
    /// `profileName` is held constant across every cycle, as production does
    /// (`activeProfile.proProfileName`). Varying it changes `proSettingsBase_*`
    /// and `proFirstSyncCompleted_*`, so the second call re-enters the
    /// fresh-device branch and the test stops exercising steady state at all.
    func test_restoringTheSeedByHandPushesItOnceThenStops() {
        let m = manager()
        m.homeSectionsLayout = edited(m.homeSectionsLayout)
        XCTAssertNotNil(m.applyFromProfileConfirmingPush(nil, profileName: "default")["homeSections"])

        m.homeSectionsLayout = LayoutCatalog.homeSections
        XCTAssertNotNil(m.applyFromProfileConfirmingPush(nil, profileName: "default")["homeSections"],
                        "the server still holds the edited array; the reset has to be transmitted")

        XCTAssertNil(m.applyFromProfileConfirmingPush(nil, profileName: "default")["homeSections"],
                     "…and then stop — the base has caught up and nothing is dirty")
    }

    /// The original intent of the seed-equality strip: a platform seed is never
    /// imposed on an account that has never had the key on the wire — not on the
    /// first cycle and not on any later one.
    func test_anUneditedLayoutIsStillNotPushedOnLaterCycles() {
        let m = manager()
        XCTAssertNil(m.applyFromProfileConfirmingPush(nil, profileName: "default")["homeSections"])
        XCTAssertNil(m.applyFromProfileConfirmingPush(nil, profileName: "default")["homeSections"])
        XCTAssertNil(m.applyFromProfileConfirmingPush(
            ProProfileSettings(profileName: "default", payload: ["playbackSpeed": .double(1.5)], updatedAt: nil),
            profileName: "default")["homeSections"])
    }

    /// Scenario: customize → sync → reset to seed → sync, against a server that
    /// actually applies what it is handed. The reset must reach the server and
    /// must not be undone by the pull that follows it.
    ///
    /// This is the shape the base-advance bug produced silently: the base moved
    /// to the seed while the push was withheld, so the next pull saw
    /// `remote != base` with nothing dirty locally, server-canonical won, and
    /// the user's reset was reverted.
    func test_resetToSeed_reachesTheServerAndIsNotRevertedByTheNextPull() {
        let m = manager()
        var server: [String: AnyCodableValue] = [:]
        func sync() {
            let push = m.applyFromProfileConfirmingPush(
                ProProfileSettings(profileName: "p", payload: server, updatedAt: nil),
                profileName: "p")
            for (key, value) in push { server[key] = value }   // sparse PATCH, jsonb ||
        }

        let customized = edited(LayoutCatalog.homeSections)
        m.homeSectionsLayout = customized
        sync()
        XCTAssertEqual(SettingsManager.layout(from: server["homeSections"]), customized,
                       "the customization has to land server-side first, or the rest proves nothing")

        m.homeSectionsLayout = LayoutCatalog.homeSections
        sync()
        XCTAssertEqual(SettingsManager.layout(from: server["homeSections"]), LayoutCatalog.homeSections,
                       "the reset must be transmitted, not withheld while the base advances anyway")

        sync()
        XCTAssertEqual(m.homeSectionsLayout, LayoutCatalog.homeSections,
                       "the following pull must not resurrect the old array")
    }

    // MARK: - Adoption

    /// A layout set on another device applies here. This is the half that
    /// breaks if the key is omitted from `asProfilePayload()` rather than from
    /// the push.
    func test_remoteLayoutIsAdopted() {
        let m = manager()
        let remote = edited(LayoutCatalog.navItems)
        _ = m.applyFromProfileConfirmingPush(
            ProProfileSettings(profileName: "default",
                               payload: ["navItems": SettingsManager.layoutValue(remote)],
                               updatedAt: nil),
            profileName: "default")
        XCTAssertEqual(m.navItemsLayout, remote)
    }

    /// Scenario: adopted, then adopted again after a further remote change.
    func test_remoteLayoutIsAdoptedOnASecondCycle() {
        let m = manager()
        let first = edited(LayoutCatalog.navItems)
        _ = m.applyFromProfileConfirmingPush(ProProfileSettings(profileName: "p", payload: ["navItems": SettingsManager.layoutValue(first)], updatedAt: nil), profileName: "p")
        var second = first
        second.swapAt(2, 3)
        _ = m.applyFromProfileConfirmingPush(ProProfileSettings(profileName: "p", payload: ["navItems": SettingsManager.layoutValue(second)], updatedAt: nil), profileName: "p")
        XCTAssertEqual(m.navItemsLayout, second)
    }

    /// An adopted array is reconciled, so a remote layout missing `settings`
    /// cannot strand the user.
    func test_adoptedLayoutIsReconciled() {
        let m = manager()
        let hostile = [LayoutItem("home", visible: true), LayoutItem("settings", visible: false)]
        _ = m.applyFromProfileConfirmingPush(
            ProProfileSettings(profileName: "p", payload: ["navItems": SettingsManager.layoutValue(hostile)], updatedAt: nil),
            profileName: "p")
        XCTAssertEqual(m.navItemsLayout.first { $0.type == "settings" }?.visible, true)
        XCTAssertEqual(Set(m.navItemsLayout.map(\.id)), Set(LayoutCatalog.navItems.map(\.id)),
                       "missing entries append rather than vanishing")
    }

    /// A section type only web knows survives the round trip through iOS. If
    /// either client parse-and-rebuilds instead of preserving unknown elements,
    /// it deletes the other's sections on its next push.
    func test_unknownSectionTypeSurvivesAdoptAndReEmit() {
        let m = manager()
        var remote = LayoutCatalog.homeSections
        remote.insert(LayoutItem("webOnlyThing", visible: true, param: "p"), at: 2)
        _ = m.applyFromProfileConfirmingPush(
            ProProfileSettings(profileName: "p", payload: ["homeSections": SettingsManager.layoutValue(remote)], updatedAt: nil),
            profileName: "p")
        XCTAssertEqual(m.homeSectionsLayout, remote)
        XCTAssertEqual(SettingsManager.layout(from: m.asProfilePayload()["homeSections"]), remote,
                       "re-emitted unchanged, in position")
    }

    /// An unrelated top-level key the server holds must not be disturbed —
    /// the sparse-PATCH guarantee.
    func test_unknownTopLevelServerKeyIsNotClobbered() {
        let m = manager()
        let push = m.applyFromProfileConfirmingPush(
            ProProfileSettings(profileName: "p", payload: ["someFutureKey": .string("v")], updatedAt: nil),
            profileName: "p")
        XCTAssertNil(push["someFutureKey"], "we must not echo a key we do not own")
    }

    // MARK: - Structural equality

    /// The sparse diff compares with `x == y`, which Swift synthesizes
    /// structurally for a Hashable enum. Reference equality would push an
    /// identical array on every sync — and, on the other client, silently
    /// discard the user's unsaved edit on reconcile.
    func test_anIdenticalLayoutIsNotPushedAsAChange() {
        let m = manager()
        m.homeSectionsLayout = edited(m.homeSectionsLayout)
        let current = SettingsManager.layoutValue(m.homeSectionsLayout)
        _ = m.applyFromProfileConfirmingPush(ProProfileSettings(profileName: "p", payload: ["homeSections": current], updatedAt: nil), profileName: "p")
        let second = m.applyFromProfileConfirmingPush(ProProfileSettings(profileName: "p", payload: ["homeSections": current], updatedAt: nil), profileName: "p")
        XCTAssertNil(second["homeSections"], "an unchanged array must not be re-pushed every cycle")
    }

    // MARK: - Pro gating

    /// Customizing is free; syncing is Pro. The server does not enforce this —
    /// writes are an explicit pass-through — so the client must simply not push.
    func test_freeTierDoesNotPushTheLayout() {
        let m = manager()
        m.proSettingsReadGated = true
        m.homeSectionsLayout = edited(m.homeSectionsLayout)
        XCTAssertNil(m.applyFromProfileConfirmingPush(nil, profileName: "p")["homeSections"])
    }

    /// Everything else stays in the free tier's push set, so it goes out on the
    /// first Pro sync. (The orchestrator sends no PATCH while the account is
    /// free — `FreeTierSettingsWriteGateTests`.)
    func test_freeTierStillPushesOrdinarySettings() {
        let m = manager()
        m.proSettingsReadGated = true
        m.playbackSpeed = 1.75
        XCTAssertEqual(m.applyFromProfileConfirmingPush(nil, profileName: "p")["playbackSpeed"], .double(1.75))
    }

    /// Free → Pro. A layout customized while gated is still dirty after the
    /// upgrade, however many gated cycles ran in between: the merge base must
    /// never advance for a key the strip withheld from the push.
    ///
    /// `profileName` is constant, as production keeps it. With a different name
    /// on the second call the manager re-enters the fresh-device branch, where
    /// an empty base makes *every* key read as changed — so the assertion below
    /// passed without the gated key ever having stayed dirty.
    func test_upgradingToProPushesTheAccumulatedLayout() {
        let m = manager()
        m.proSettingsReadGated = true
        let customized = edited(m.homeSectionsLayout)
        m.homeSectionsLayout = customized
        XCTAssertNil(m.applyFromProfileConfirmingPush(nil, profileName: "p")["homeSections"])
        XCTAssertNil(m.applyFromProfileConfirmingPush(nil, profileName: "p")["homeSections"],
                     "still gated, still withheld")
        XCTAssertNil(m.applyFromProfileConfirmingPush(nil, profileName: "p")["homeSections"])

        m.proSettingsReadGated = false
        XCTAssertEqual(SettingsManager.layout(from: m.applyFromProfileConfirmingPush(nil, profileName: "p")["homeSections"]),
                       customized,
                       "everything the user customized while free must upload on the first Pro cycle")
    }

    /// The same rule with a server view in play: a gated device that can see the
    /// server must not let the base converge on a value it never sent.
    func test_freeTierWithAServerView_keepsTheLayoutDirty() {
        let m = manager()
        m.proSettingsReadGated = true
        let customized = edited(m.homeSectionsLayout)
        m.homeSectionsLayout = customized
        let remote = ProProfileSettings(profileName: "p", payload: ["playbackSpeed": .double(1.0)], updatedAt: nil)
        XCTAssertNil(m.applyFromProfileConfirmingPush(remote, profileName: "p")["homeSections"])
        XCTAssertNil(m.applyFromProfileConfirmingPush(remote, profileName: "p")["homeSections"])

        m.proSettingsReadGated = false
        XCTAssertEqual(SettingsManager.layout(from: m.applyFromProfileConfirmingPush(remote, profileName: "p")["homeSections"]),
                       customized)
    }

    // MARK: - .deviceWins must not let an untouched seed outrank a real remote layout

    /// The gap the withheld-key fix left open. `rollingBackWithheldKeys` correctly drops a
    /// withheld key from `base` rather than defaulting it, so a real customization
    /// that was never sent keeps reading as dirty (see the free→Pro tests above).
    /// But the steady-state merge reads a MISSING base entry as "local changed"
    /// even when local is still the untouched platform seed — so under
    /// `.deviceWins` an untouched seed looked like a genuine edit, won the
    /// conflict, and overwrote the arrangement another device had actually
    /// customized and synced.
    func test_deviceWins_untouchedSeedDoesNotClobberARemoteLayout_homeSections() {
        let m = manager()
        m.syncConflictStrategy = .deviceWins
        // First cycle establishes a base with no entry for "homeSections": the
        // server view doesn't carry it and this device never touched it, so
        // strippingUnsyncableLayoutKeys withholds it and rollingBackWithheldKeys
        // rolls the base entry back — the precondition this test is about.
        XCTAssertNil(m.applyFromProfileConfirmingPush(
            ProProfileSettings(profileName: "p", payload: ["playbackSpeed": .double(1.0)], updatedAt: nil),
            profileName: "p")["homeSections"])

        let remoteLayout = edited(LayoutCatalog.homeSections)
        let push = m.applyFromProfileConfirmingPush(
            ProProfileSettings(profileName: "p",
                               payload: ["homeSections": SettingsManager.layoutValue(remoteLayout)],
                               updatedAt: nil),
            profileName: "p")

        XCTAssertEqual(m.homeSectionsLayout, remoteLayout,
                       "an untouched seed must not out-rank a layout another device actually arranged")
        XCTAssertNil(push["homeSections"], "nothing to push — this device never customized the key")
    }

    /// The other half of the same table: a real customization this device made,
    /// but never got to send (e.g. while free), must still win a genuine
    /// `.deviceWins` conflict even though `base` has no entry for the key. This is
    /// the free→Pro case the withheld-key fix protects, and it must keep passing.
    func test_deviceWins_aRealLocalCustomizationStillWinsWithNoBaseEntry() {
        let m = manager()
        m.syncConflictStrategy = .deviceWins
        m.proSettingsReadGated = true
        let customizedLocal = edited(m.homeSectionsLayout)
        m.homeSectionsLayout = customizedLocal
        XCTAssertNil(m.applyFromProfileConfirmingPush(nil, profileName: "p")["homeSections"],
                     "gated: withheld, base stays without an entry for the key")

        m.proSettingsReadGated = false
        var customizedRemote = LayoutCatalog.homeSections
        customizedRemote.swapAt(2, 3)
        let push = m.applyFromProfileConfirmingPush(
            ProProfileSettings(profileName: "p",
                               payload: ["homeSections": SettingsManager.layoutValue(customizedRemote)],
                               updatedAt: nil),
            profileName: "p")

        XCTAssertEqual(SettingsManager.layout(from: push["homeSections"]), customizedLocal,
                       "this device's own customization must still win a genuine conflict")
        XCTAssertEqual(m.homeSectionsLayout, customizedLocal,
                       "…and must not be overwritten locally by the losing remote value")
    }

    /// The seed table this fix reads from has two entries. A fix wired for
    /// `homeSections` alone and not `navItems` is a live bug.
    func test_deviceWins_untouchedSeedDoesNotClobberARemoteLayout_navItems() {
        let m = manager()
        m.syncConflictStrategy = .deviceWins
        XCTAssertNil(m.applyFromProfileConfirmingPush(
            ProProfileSettings(profileName: "p", payload: ["playbackSpeed": .double(1.0)], updatedAt: nil),
            profileName: "p")["navItems"])

        let remoteLayout = edited(LayoutCatalog.navItems)
        let push = m.applyFromProfileConfirmingPush(
            ProProfileSettings(profileName: "p",
                               payload: ["navItems": SettingsManager.layoutValue(remoteLayout)],
                               updatedAt: nil),
            profileName: "p")

        XCTAssertEqual(m.navItemsLayout, remoteLayout,
                       "the seed table has two entries; wiring only one is still the bug")
        XCTAssertNil(push["navItems"])
    }

    // MARK: - quickActionButtons: a PROMOTION, not a new key

    // `quickActionsLayout` was device-local through 26.8, so devices legitimately hold
    // different arrangements and the server holds none. Maintainer decision, 2026-09-15: NO auto-push
    // on upgrade or first sync — the key enters the payload on the user's first
    // DELIBERATE edit, and until then this device follows whatever the server holds.
    // `carPlayControls` is the wrong model to copy: it had no prior state to destroy.

    private let qab = "quickActionButtons"

    /// A Quick Actions row arranged on this device while the key was still local —
    /// written the way 26.8 wrote it, straight to UserDefaults, so nothing marks it as
    /// an edit made since the key started syncing.
    @discardableResult
    private func preUpgradeArrangement() throws -> [LayoutItem] {
        var layout = LayoutEditorModel.setVisible(LayoutCatalog.quickActions, id: "search#", visible: true)
        layout.swapAt(0, 1)
        defaults.set(try JSONEncoder().encode(layout), forKey: "quickActionsLayout")
        return manager().quickActionsLayout
    }

    /// The editor's write — what `QuickActionsSettingsView` does on a toggle.
    @discardableResult
    private func editQuickActions(_ m: SettingsManager, showing id: String = "sleepTimer#") -> [LayoutItem] {
        m.quickActionsLayout = LayoutEditorModel.setVisible(m.quickActionsLayout, id: id, visible: true)
        return m.quickActionsLayout
    }

    /// Another device's deliberately edited row, as the server holds it.
    private func anotherDevicesRow() -> [LayoutItem] {
        var layout = LayoutEditorModel.setVisible(LayoutCatalog.quickActions, id: "history#", visible: true)
        layout.swapAt(2, 3)
        return layout
    }

    /// The state of a device that synced settings on 26.8: a base snapshot with no entry
    /// for the new key, so every later cycle is the steady-state three-way merge.
    private func upgradedFrom268(profile: String = "p") throws {
        defaults.set(try JSONEncoder().encode(["playbackSpeed": AnyCodableValue.double(1.0)]),
                     forKey: "proSettingsBase_\(profile)")
        defaults.set(true, forKey: "proFirstSyncCompleted_\(profile)")
    }

    func test_quickActionButtons_isARegisteredLayoutWireKey_carriedAsAString() {
        XCTAssertTrue(SettingsManager.layoutWireKeys.contains(qab))
        XCTAssertEqual(SettingsManager.layoutSeeds[qab], LayoutCatalog.quickActions)
        let value = manager().asProfilePayload()[qab]
        guard case .string? = value else {
            return XCTFail("quickActionButtons must travel as a JSON STRING (an array kills settings decode on 26.8), got \(String(describing: value))")
        }
        XCTAssertEqual(SettingsManager.layout(from: value), manager().quickActionsLayout)
        XCTAssertTrue(SettingsManager.settingValuesEqual(
            .string(#"[{"param":"","type":"search","visible":true}]"#),
            .string(#"[{"type":"search","visible":true,"param":""}]"#), forKey: qab),
                      "compared parsed, never as bytes")
    }

    /// (1) A device whose user never touches the row never sends the key — not on the
    /// first sync, not across later cycles, and not when an UNRELATED key's edit makes a
    /// push happen. Run against every entry into `applyFromProfile`, because each one
    /// builds its push set differently.
    func test_neverEditedRow_isNeverSent_throughAnyEntryPoint_evenWhenAnUnrelatedKeyPushes() throws {
        let entryPoints: [(name: String, setUp: () throws -> Void, server: [String: AnyCodableValue]?)] = [
            ("fresh device, no server view", {}, nil),
            ("fresh device, server view", {}, ["playbackSpeed": .double(1.0)]),
            ("legacy first-sync migration", {
                self.defaults.set(true, forKey: "proFirstSyncCompleted_p")
            }, ["playbackSpeed": .double(1.0)]),
            ("upgraded from 26.8, steady state", { try self.upgradedFrom268() }, ["playbackSpeed": .double(1.0)]),
            ("upgraded from 26.8, offline", { try self.upgradedFrom268() }, nil),
        ]
        for entry in entryPoints {
            defaults.removePersistentDomain(forName: suiteName)
            try entry.setUp()
            let arranged = try preUpgradeArrangement()
            let m = manager()
            var server = entry.server
            func sync() -> [String: AnyCodableValue] {
                let push = m.applyFromProfileConfirmingPush(
                    server.map { ProProfileSettings(profileName: "p", payload: $0, updatedAt: nil) },
                    profileName: "p")
                if server != nil { for (k, v) in push { server?[k] = v } }
                return push
            }

            XCTAssertNil(sync()[qab], "\(entry.name): first sync")
            XCTAssertNil(sync()[qab], "\(entry.name): second sync")
            m.playbackSpeed = 1.75
            let unrelated = sync()
            XCTAssertEqual(unrelated["playbackSpeed"], .double(1.75),
                           "\(entry.name): positive control — the unrelated edit must actually push")
            XCTAssertNil(unrelated[qab], "\(entry.name): an unrelated key's push carried the Quick Actions row")
            XCTAssertNil(server?[qab], "\(entry.name): the server received a row nobody edited")
            XCTAssertEqual(m.quickActionsLayout, arranged, "\(entry.name): the local arrangement moved")
        }
    }

    /// (2) The first deliberate edit puts the key on the wire, as a JSON string holding
    /// the edited arrangement.
    func test_deliberateEdit_sendsTheRowAsAJsonString() throws {
        try upgradedFrom268()
        try preUpgradeArrangement()
        let m = manager()
        let remote = ProProfileSettings(profileName: "p", payload: ["playbackSpeed": .double(1.0)], updatedAt: nil)
        XCTAssertNil(m.applyFromProfileConfirmingPush(remote, profileName: "p")[qab], "precondition: not sent before the edit")

        let edited = editQuickActions(m)
        XCTAssertTrue(m.quickActionButtonsDeliberatelyEdited)
        let value = m.applyFromProfileConfirmingPush(remote, profileName: "p")[qab]

        guard case .string? = value else {
            return XCTFail("a deliberate edit must be sent as a JSON STRING, got \(String(describing: value))")
        }
        XCTAssertEqual(SettingsManager.layout(from: value), edited)
    }

    /// (3) Inbound resolves EXACTLY like `homeSections`/`navItems`/`carPlayControls` —
    /// "Respect `syncConflictStrategy` in all code paths". Only the outbound side differs.
    ///
    /// - A row still equal to the seed is untouched, so it reads clean and adopts the
    ///   server's row under every strategy.
    /// - A row arranged while the key was device-local has no base entry, so against a
    ///   server row it is a genuine conflict: `.ask`/`.serverWins` adopt the server's,
    ///   `.deviceWins` keeps it.
    ///
    /// In every case nothing is SENT — the row has not been deliberately edited since the
    /// key started syncing — and adopting does not count as an edit.
    func test_inbound_neverEditedDevice_resolvesByStrategy_likeTheSiblingLayoutKeys() throws {
        let cases: [(strategy: SyncStrategy, local: String, adopts: Bool)] = [
            (.ask, "seed", true), (.serverWins, "seed", true), (.deviceWins, "seed", true),
            (.ask, "pre-upgrade", true), (.serverWins, "pre-upgrade", true), (.deviceWins, "pre-upgrade", false),
        ]
        for c in cases {
            defaults.removePersistentDomain(forName: suiteName)
            try upgradedFrom268()
            if c.local == "pre-upgrade" { try preUpgradeArrangement() }
            let m = manager()
            m.syncConflictStrategy = c.strategy
            let before = m.quickActionsLayout
            let label = "\(c.strategy), \(c.local)"
            let first = anotherDevicesRow()

            let push = m.applyFromProfileConfirmingPush(
                ProProfileSettings(profileName: "p", payload: [qab: SettingsManager.layoutValue(first)], updatedAt: nil),
                profileName: "p")
            XCTAssertEqual(m.quickActionsLayout, c.adopts ? first : before, "\(label): first server row")
            XCTAssertNil(push[qab], "\(label): a row nobody edited was sent")
            XCTAssertFalse(m.quickActionButtonsDeliberatelyEdited, "\(label): sync marked the row as edited")

            var second = first
            second.swapAt(0, 4)
            let push2 = m.applyFromProfileConfirmingPush(
                ProProfileSettings(profileName: "p", payload: [qab: SettingsManager.layoutValue(second)], updatedAt: nil),
                profileName: "p")
            XCTAssertEqual(m.quickActionsLayout, c.adopts ? second : before, "\(label): later server row")
            XCTAssertNil(push2[qab], "\(label): a row nobody edited was sent on a later cycle")
        }
    }

    /// Scenario: `.deviceWins` keeps a pre-upgrade arrangement against another device's row
    /// — and still does not send it, cycle after cycle, until the user edits the row here.
    /// The first deliberate edit sends it, and it reaches the server.
    func test_deviceWins_keptPreUpgradeRow_isWithheldUntilADeliberateEdit_thenSent() throws {
        try upgradedFrom268()
        let arranged = try preUpgradeArrangement()
        let m = manager()
        m.syncConflictStrategy = .deviceWins
        var server: [String: AnyCodableValue] = [qab: SettingsManager.layoutValue(anotherDevicesRow())]
        func sync() -> [String: AnyCodableValue] {
            let push = m.applyFromProfileConfirmingPush(
                ProProfileSettings(profileName: "p", payload: server, updatedAt: nil), profileName: "p")
            for (k, v) in push { server[k] = v }
            return push
        }

        for cycle in 1...3 {
            XCTAssertNil(sync()[qab], "cycle \(cycle): a kept but never-edited row was sent")
            XCTAssertEqual(m.quickActionsLayout, arranged, "cycle \(cycle): .deviceWins must keep the local row")
        }
        XCTAssertEqual(SettingsManager.layout(from: server[qab]), anotherDevicesRow(),
                       "the other device's row must still be what the server holds")

        let mine = editQuickActions(m)
        XCTAssertEqual(SettingsManager.layout(from: sync()[qab]), mine, "the first deliberate edit must be sent")
        XCTAssertEqual(SettingsManager.layout(from: server[qab]), mine, "…and land server-side")
        XCTAssertEqual(m.quickActionsLayout, mine)
    }

    /// (3) continued — once this device has edited, the key is an ordinary layout key:
    /// its edit pushes, a remote change it did not contest is adopted, and a genuine
    /// conflict (both sides changed since the base) goes by `syncConflictStrategy`.
    func test_inbound_afterADeliberateEdit_followsTheThreeWayMerge() throws {
        let cases: [(strategy: SyncStrategy, localWins: Bool)] = [
            (.ask, false), (.serverWins, false), (.deviceWins, true),
        ]
        for c in cases {
            defaults.removePersistentDomain(forName: suiteName)
            try upgradedFrom268()
            let m = manager()
            m.syncConflictStrategy = c.strategy
            var server: [String: AnyCodableValue] = ["playbackSpeed": .double(1.0)]
            func sync() {
                let push = m.applyFromProfileConfirmingPush(
                    ProProfileSettings(profileName: "p", payload: server, updatedAt: nil), profileName: "p")
                for (k, v) in push { server[k] = v }
            }

            let mine = editQuickActions(m)
            sync()
            XCTAssertEqual(SettingsManager.layout(from: server[qab]), mine, "\(c.strategy): the edit did not reach the server")

            var theirs = mine
            theirs.swapAt(1, 2)
            server[qab] = SettingsManager.layoutValue(theirs)
            sync()
            XCTAssertEqual(m.quickActionsLayout, theirs, "\(c.strategy): an uncontested remote change was not adopted")

            var theirsAgain = theirs
            theirsAgain.swapAt(3, 4)
            server[qab] = SettingsManager.layoutValue(theirsAgain)
            let mineAgain = editQuickActions(m, showing: "notes#")
            sync()
            XCTAssertEqual(m.quickActionsLayout, c.localWins ? mineAgain : theirsAgain,
                           "\(c.strategy): a genuine conflict must resolve like every other layout key")
        }
    }

    /// (4) An inbound value that is not a layout leaves the local arrangement exactly as it
    /// was — no throw, no reseed, no adoption — edited or not.
    func test_EDGE_inbound_unparseableOrWrongShape_leavesTheLocalRowUntouched() throws {
        let hostile: [(name: String, value: AnyCodableValue)] = [
            ("not JSON", .string("not a layout")),
            ("a number", .int(7)),
            ("a JSON object, not an array", .string(#"{"type":"search","visible":true,"param":""}"#)),
            ("an array of non-objects", .string("[1,2,3]")),
            ("a bool", .bool(true)),
        ]
        for edited in [false, true] {
            for h in hostile {
                defaults.removePersistentDomain(forName: suiteName)
                try upgradedFrom268()
                try preUpgradeArrangement()
                let m = manager()
                if edited { editQuickActions(m) }
                let before = m.quickActionsLayout

                _ = m.applyFromProfileConfirmingPush(
                    ProProfileSettings(profileName: "p", payload: [qab: h.value], updatedAt: nil), profileName: "p")
                _ = m.applyFromProfileConfirmingPush(
                    ProProfileSettings(profileName: "p", payload: [qab: h.value], updatedAt: nil), profileName: "p")

                XCTAssertEqual(m.quickActionsLayout, before, "\(h.name), edited=\(edited): the local row moved")
                XCTAssertEqual(manager().quickActionsLayout, before, "\(h.name), edited=\(edited): …on disk too")
            }
        }
    }

    /// A deliberate edit that has never been reconciled (no base entry — it came before
    /// this device's first post-upgrade sync, or offline) meets another device's row. Both
    /// sides count as changed, so it is a genuine conflict and `syncConflictStrategy`
    /// decides, as it does for every sibling layout key: `.deviceWins` keeps the edit and
    /// sends it; `.ask`/`.serverWins` adopt the server's row and send nothing.
    func test_deliberateEditWithNoBase_resolvesByStrategy_againstAnotherDevicesRow() throws {
        let cases: [(strategy: SyncStrategy, localWins: Bool)] = [
            (.ask, false), (.serverWins, false), (.deviceWins, true),
        ]
        for c in cases {
            defaults.removePersistentDomain(forName: suiteName)
            try upgradedFrom268()
            try preUpgradeArrangement()
            let m = manager()
            m.syncConflictStrategy = c.strategy
            let mine = editQuickActions(m)
            let theirs = anotherDevicesRow()

            let push = m.applyFromProfileConfirmingPush(
                ProProfileSettings(profileName: "p", payload: [qab: SettingsManager.layoutValue(theirs)], updatedAt: nil),
                profileName: "p")

            XCTAssertEqual(m.quickActionsLayout, c.localWins ? mine : theirs, "\(c.strategy): local row")
            if c.localWins {
                XCTAssertEqual(SettingsManager.layout(from: push[qab]), mine, "\(c.strategy): the kept edit was not sent")
            } else {
                XCTAssertNil(push[qab], "\(c.strategy): the losing edit was sent anyway")
            }
        }
    }

    /// On the fresh-device path a key both sides hold is settled by `syncConflictStrategy` (the server's
    /// rule with an empty base): `.ask`/`.serverWins` adopt the server's row, `.deviceWins` keeps the edit
    /// and sends it. An edited Quick Actions row goes exactly the way an edited `homeSections` does — no special case. Both
    /// keys run through the same cases, so a divergence between them is what fails.
    func test_deliberateEditOnAFreshDevice_followsTheStrategy_exactlyLikeHomeSections() {
        var otherHome = LayoutCatalog.homeSections
        otherHome.swapAt(2, 3)
        let rows: [(key: String, edit: (SettingsManager) -> Void,
                    read: (SettingsManager) -> [LayoutItem], remote: [LayoutItem])] = [
            (qab, { _ = self.editQuickActions($0) }, { $0.quickActionsLayout }, anotherDevicesRow()),
            ("homeSections", { $0.homeSectionsLayout = self.edited($0.homeSectionsLayout) },
             { $0.homeSectionsLayout }, otherHome),
        ]
        for strategy in [SyncStrategy.ask, .serverWins, .deviceWins] {
            for row in rows {
                defaults.removePersistentDomain(forName: suiteName)
                let m = manager()
                m.syncConflictStrategy = strategy
                row.edit(m)
                let mine = row.read(m)

                let push = m.applyFromProfileConfirmingPush(
                    ProProfileSettings(profileName: "p",
                                       payload: [row.key: SettingsManager.layoutValue(row.remote),
                                                 "playbackSpeed": .double(1.0)],
                                       updatedAt: nil),
                    profileName: "p")

                if strategy == .deviceWins {
                    XCTAssertEqual(row.read(m), mine, "\(strategy), \(row.key): the device's edit is kept")
                    XCTAssertEqual(SettingsManager.layout(from: push[row.key]), mine, "\(strategy), \(row.key): and sent")
                } else {
                    XCTAssertEqual(row.read(m), row.remote, "\(strategy), \(row.key): fresh adopt")
                    XCTAssertNil(push[row.key], "\(strategy), \(row.key): nothing to send — the server's row won")
                }
            }
        }
    }

    /// Never-prune: a Quick Action a newer build added survives adoption here and goes
    /// back out, in position, on this device's next edit.
    func test_unknownQuickActionType_survivesAdoptionAndReEmit() throws {
        try upgradedFrom268()
        let m = manager()
        var remote = LayoutCatalog.quickActions
        remote.insert(LayoutItem("teleport", visible: true), at: 1)

        _ = m.applyFromProfileConfirmingPush(
            ProProfileSettings(profileName: "p", payload: [qab: SettingsManager.layoutValue(remote)], updatedAt: nil),
            profileName: "p")
        XCTAssertEqual(m.quickActionsLayout, remote)

        let mine = editQuickActions(m)
        let push = m.applyFromProfileConfirmingPush(
            ProProfileSettings(profileName: "p", payload: [qab: SettingsManager.layoutValue(remote)], updatedAt: nil),
            profileName: "p")
        let sent = try XCTUnwrap(SettingsManager.layout(from: push[qab]))
        XCTAssertEqual(sent, mine)
        XCTAssertEqual(sent.firstIndex { $0.type == "teleport" }, 1, "the unknown entry must go back out in position")
    }

    // MARK: - EDGE: payload size

    /// There is no settings-specific cap; the only ceiling is a global 1MB
    /// request-body limit, and exceeding it fails the ENTIRE patch with
    /// `400 invalid body`, taking unrelated settings down with it. A pessimistic
    /// layout is nowhere near it — this pins that, so no client cap is needed.
    func test_aPessimisticLayoutIsAFractionOfTheRequestLimit() throws {
        let m = manager()
        m.homeSectionsLayout = LayoutCatalog.homeSections
            + (0..<40).map { _ in LayoutItem("group", visible: true, param: UUID().uuidString) }
        let data = try JSONEncoder().encode(m.asProfilePayload())
        XCTAssertLessThan(data.count, 20_000, "a 46-section layout should be single-digit KB against a 1MB limit")
    }
}
