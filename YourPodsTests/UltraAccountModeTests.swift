import XCTest
@testable import YourPods

/// The persisted "Ultra only" mode value: the id of the saved YourPods profile this
/// device uses for Ultra only. It is the raw stored value. `UltraAccountResolver` is its only reader outside
/// `SettingsManager`, and the absent value must keep today's behaviour everywhere.
@MainActor
final class UltraAccountModeTests: XCTestCase {

    private var suiteName: String!
    private var defaults: UserDefaults!

    override func setUp() {
        super.setUp()
        suiteName = "UltraAccountModeTests.\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suiteName)
    }

    override func tearDown() {
        defaults.removePersistentDomain(forName: suiteName)
        super.tearDown()
    }

    // MARK: - The stored value

    func test_ultraOnlyProfileID_isAbsentByDefault_andRoundTrips() {
        let settings = SettingsManager(defaults: defaults)
        XCTAssertNil(settings.ultraOnlyProfileID, "Mode absent is today's behaviour: a fresh install must not carry the value")
        XCTAssertNil(defaults.object(forKey: SettingsManager.ultraOnlyProfileIDKey))

        settings.ultraOnlyProfileID = "profile-1"
        XCTAssertEqual(defaults.string(forKey: SettingsManager.ultraOnlyProfileIDKey), "profile-1")
        XCTAssertEqual(SettingsManager(defaults: defaults).ultraOnlyProfileID, "profile-1",
                       "A second manager over the same defaults (a relaunch) reads the same value")
        XCTAssertNil(defaults.object(forKey: SettingsManager.proTierAccountKey),
                     "The mode is not part of an account's tier memory: setting it claims no account")

        settings.ultraOnlyProfileID = nil
        XCTAssertNil(defaults.object(forKey: SettingsManager.ultraOnlyProfileIDKey), "nil removes the key; it never stores an empty string")
        XCTAssertNil(SettingsManager(defaults: defaults).ultraOnlyProfileID)
    }

    func test_ultraOnlyProfileID_usesTheDocumentedKey() {
        XCTAssertEqual(SettingsManager.ultraOnlyProfileIDKey, "ultraOnlyProfileID",
                       "Shipped builds keep this key: renaming it would drop every listener's mode")
    }

    func test_ultraOnlyProfileID_isObservable() {
        let settings = SettingsManager(defaults: defaults)
        let changed = expectation(description: "observation fires when the value is set")
        withObservationTracking {
            _ = settings.ultraOnlyProfileID
        } onChange: {
            changed.fulfill()
        }
        settings.ultraOnlyProfileID = "profile-1"
        wait(for: [changed], timeout: 5)
    }

    // MARK: - Device-only

    /// Device-only, never a synced key. Two proofs: the settings payload this device would send does not carry it,
    /// and the production tree names it nowhere that talks to a server.
    func test_theModeKey_isInNoSyncedSettingsPayload() throws {
        let settings = SettingsManager(defaults: defaults)
        settings.ultraOnlyProfileID = "profile-1"
        let payload = settings.asProfilePayload()
        XCTAssertNil(payload[SettingsManager.ultraOnlyProfileIDKey], "The mode is not a synced key")
        XCTAssertFalse(payload.values.contains(.string("profile-1")), "The profile id does not ride in any other key either")

        let files = try SourceScanning.swiftSources(under: Self.productionRoots)
        let settingsPath = "YourPods/YourPods/State/SettingsManager.swift"
        XCTAssertTrue(files.contains { $0.path == settingsPath }, "The scan must see SettingsManager.swift")

        // The stored key's string literal appears in SettingsManager.swift and nowhere else.
        let literalFiles = Self.paths(naming: "\"ultraOnlyProfileID\"", in: files)
        XCTAssertEqual(literalFiles, [settingsPath], "The key literal belongs to SettingsManager alone")

        // The name appears, as an identifier or a literal, in no file under Services/Sync/ or Networking/.
        let wireFiles = files.filter { $0.path.contains("/Services/Sync/") || $0.path.contains("/Networking/") }
        XCTAssertFalse(wireFiles.isEmpty, "The scan must see the sync and networking sources, or it proves nothing")
        XCTAssertEqual(Self.paths(naming: "ultraOnlyProfileID", in: wireFiles), [],
                       "No sync or networking file may read, write or send the mode")
    }

    /// Positive controls: the scan must flag planted source, so the guard above cannot pass by finding nothing.
    func test_theModeScan_flagsPlantedSource() {
        let planted = [
            (path: "Services/Sync/Planted.swift", text: "let k = \"ultraOnlyProfileID\""),
            (path: "Networking/Planted.swift", text: "settings.ultraOnlyProfileID = nil"),
            (path: "State/Commented.swift", text: "// \"ultraOnlyProfileID\" in a comment is not a use"),
        ]
        XCTAssertEqual(Self.paths(naming: "\"ultraOnlyProfileID\"", in: planted), ["Services/Sync/Planted.swift"])
        XCTAssertEqual(Self.paths(naming: "ultraOnlyProfileID", in: planted),
                       ["Networking/Planted.swift", "Services/Sync/Planted.swift"])
    }

    // MARK: - Scan helpers

    /// Every Swift tree that ships (the roots `UltraGuardTests` scans), `Mac/` included.
    private static let productionRoots = ["YourPods/YourPods", "YourPodsWidgets", "YourPodsWatch", "YourPodsComplication"]

    /// The sorted paths whose code (comments blanked, string text kept) contains `needle`.
    private static func paths(naming needle: String, in files: [(path: String, text: String)]) -> [String] {
        files.filter { !SourceScanning.indices(of: needle, in: SourceScanning.masked($0.text, keepStrings: true)).isEmpty }
            .map(\.path)
            .sorted()
    }
}
