import XCTest
@testable import YourPods

@MainActor
final class CarPlayControlsStorageTests: XCTestCase {

    private var defaults: UserDefaults!
    private var suiteName: String!

    override func setUp() async throws {
        suiteName = "carplay-controls-\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suiteName)
    }

    override func tearDown() async throws {
        defaults.removePersistentDomain(forName: suiteName)
    }

    private func manager() -> SettingsManager { SettingsManager(defaults: defaults) }

    func test_carPlayControlsLayout_defaultsToTheSeed() {
        XCTAssertEqual(manager().carPlayControlsLayout.map(\.type),
                       LayoutCatalog.carPlayControls.map(\.type))
    }

    func test_carPlayControlsLayout_persistsAVisibilityChange() {
        let m = manager()
        m.carPlayControlsLayout = LayoutEditorModel.setVisible(
            m.carPlayControlsLayout, id: "trimSilence#", visible: true)

        let reread = manager().carPlayControlsLayout
        XCTAssertTrue(reread.first { $0.type == "trimSilence" }?.visible ?? false)
    }

    func test_carPlayControlsLayout_persistsAReorder() {
        let m = manager()
        let rows = m.carPlayControlsLayout.map(\.id)
        m.carPlayControlsLayout = LayoutEditorModel.move(
            m.carPlayControlsLayout, editableRowIDs: rows,
            from: IndexSet(integer: 0), to: 3)

        XCTAssertNotEqual(manager().carPlayControlsLayout.map(\.type),
                          LayoutCatalog.carPlayControls.map(\.type))
    }

    /// One unreadable element must never reset the whole arrangement.
    func test_EDGE_read_preservesAnUndecodableElement_ratherThanResettingEverything() {
        let json = """
        [{"type":"playbackRate","visible":true,"param":""},{"nonsense":1}]
        """
        defaults.set(json.data(using: .utf8), forKey: "carPlayControlsLayout")

        let layout = manager().carPlayControlsLayout
        XCTAssertTrue(layout.contains { $0.isForeign }, "the foreign entry was dropped")
        XCTAssertTrue(layout.contains { $0.type == "playbackRate" })
    }

    func test_EDGE_read_fallsBackToSeed_whenStoredDataIsCorrupt() {
        defaults.set(Data([0xFF, 0xFE]), forKey: "carPlayControlsLayout")
        XCTAssertEqual(manager().carPlayControlsLayout.map(\.type),
                       LayoutCatalog.carPlayControls.map(\.type))
    }

    /// A control added by a future build survives this build untouched.
    func test_EDGE_anUnknownTypeSurvivesAReadWriteCycle() {
        let json = """
        [{"type":"playbackRate","visible":true,"param":""},{"type":"teleport","visible":true,"param":""}]
        """
        defaults.set(json.data(using: .utf8), forKey: "carPlayControlsLayout")

        let m = manager()
        m.carPlayControlsLayout = m.carPlayControlsLayout   // round-trip
        XCTAssertTrue(manager().carPlayControlsLayout.contains { $0.type == "teleport" })
    }
}

// MARK: - Sync

@MainActor
final class CarPlayControlsSyncTests: XCTestCase {

    private var suiteName: String!
    private var defaults: UserDefaults!

    override func setUp() async throws {
        try await super.setUp()
        suiteName = "CarPlayControlsSyncTests.\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suiteName)
    }

    override func tearDown() async throws {
        defaults.removePersistentDomain(forName: suiteName)
        try await super.tearDown()
    }

    private func manager() -> SettingsManager { SettingsManager(defaults: defaults) }

    /// The wire form is a JSON-encoded STRING, never a raw array.
    ///
    /// `AnyCodableValue` on every build up to and including 26.8 throws on an
    /// array, and that failure is not scoped to the offending key — it fails the
    /// entire `GET /settings/profile` decode, which ProSyncOrchestrator treats as
    /// "no server view". A raw array here would silently kill sync of every
    /// setting on those devices.
    func test_carPlayControls_encodesAsAString_notAnArray() {
        let value = SettingsManager.layoutValue(LayoutCatalog.carPlayControls)
        guard case .string = value else {
            return XCTFail("carPlayControls must be a JSON string, got \(value)")
        }
    }

    func test_carPlayControls_isARegisteredLayoutWireKey() {
        XCTAssertTrue(SettingsManager.layoutWireKeys.contains("carPlayControls"))
    }

    /// Registration without a seed entry silently breaks the
    /// "never push an untouched default" behaviour, which is keyed off this map.
    func test_carPlayControls_hasASeedRegistered() {
        XCTAssertEqual(SettingsManager.layoutSeeds["carPlayControls"], LayoutCatalog.carPlayControls)
    }

    func test_carPlayControls_roundTripsThroughTheStringEncoding() {
        let original = LayoutEditorModel.setVisible(
            LayoutCatalog.carPlayControls, id: "favorite#", visible: true)
        let decoded = SettingsManager.layout(from: SettingsManager.layoutValue(original))
        XCTAssertEqual(decoded?.map(\.type), original.map(\.type))
        XCTAssertEqual(decoded?.first { $0.type == "favorite" }?.visible, true)
    }

    /// EDGE: the server coerces an array arriving under a registered layout key
    /// into a JSON string, so a reader CAN see a string where a writer sent an
    /// array. Both shapes must decode.
    func test_EDGE_carPlayControls_stillDecodesABareArray() {
        let array = AnyCodableValue.array(LayoutCatalog.carPlayControls.map(\.wireValue))
        XCTAssertNotNil(SettingsManager.layout(from: array))
    }

    /// EDGE: garbage under the key leaves stored state untouched rather than
    /// throwing or reseeding.
    func test_EDGE_carPlayControls_garbageIsRejectedRatherThanAdopted() {
        XCTAssertNil(SettingsManager.layout(from: .string("not a layout")))
        XCTAssertNil(SettingsManager.layout(from: .int(7)))
    }

    /// Comparison is parsed, never byte-for-byte: a byte compare produces an
    /// unbounded push loop under deviceWins.
    func test_carPlayControls_comparesParsed_notAsRawStrings() {
        let a = AnyCodableValue.string(#"[{"param":"","type":"playbackRate","visible":true}]"#)
        let b = AnyCodableValue.string(#"[{"type":"playbackRate","visible":true,"param":""}]"#)
        XCTAssertTrue(SettingsManager.settingValuesEqual(a, b, forKey: "carPlayControls"),
                      "key order must not read as a change")
    }

    // MARK: - The two registration sites nothing was guarding

    /// Mirrors `SettingsSyncLayoutTests.test_asProfilePayload_alwaysCarriesTheLayoutKeys`.
    /// Covers `asProfilePayload`'s `"carPlayControls"` line — deleting it makes
    /// this fail.
    func test_asProfilePayload_alwaysCarriesTheCarPlayControlsKey() {
        let payload = manager().asProfilePayload()
        XCTAssertNotNil(payload["carPlayControls"],
                        "the key must be present for the merge to adopt a remote value, even when it is not pushed")
    }

    /// Mirrors `SettingsSyncLayoutTests.test_remoteLayoutIsAdopted`. Drives
    /// adoption through the real entry point, since `applyServerValues` is
    /// private. Covers its `"carPlayControls"` line — deleting it makes this
    /// fail.
    func test_remoteCarPlayControlsValueIsAdoptedIntoTheLocalLayout() {
        let m = manager()
        let remote = LayoutEditorModel.setVisible(
            LayoutCatalog.carPlayControls, id: "favorite#", visible: true)
        XCTAssertNotEqual(remote, LayoutCatalog.carPlayControls,
                          "the remote value must actually differ from the seed, or adopting it proves nothing")

        _ = m.applyFromProfileConfirmingPush(
            ProProfileSettings(profileName: "p",
                               payload: ["carPlayControls": SettingsManager.layoutValue(remote)],
                               updatedAt: nil),
            profileName: "p")

        XCTAssertEqual(m.carPlayControlsLayout, remote)
    }
}
