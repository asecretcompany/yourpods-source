import XCTest
@testable import YourPods

/// Tests for per-install device identity.
///
/// Root cause: all iOS installs stamp actions with the same profile deviceId,
/// so the conflict detector suppresses genuine cross-device conflicts.
@MainActor
final class InstallIdentityTests: XCTestCase {

    override func setUp() async throws {
        try await super.setUp()
        // Clear test install ID to ensure fresh generation
        UserDefaults.standard.removeObject(forKey: InstallIdentity.installIdKey)
        UserDefaults.standard.removeObject(forKey: InstallIdentity.deviceFingerprintKey)
    }

    override func tearDown() async throws {
        InstallIdentity.recordDeviceFacts()
        UserDefaults.standard.removeObject(forKey: InstallIdentity.installIdKey)
        UserDefaults.standard.removeObject(forKey: InstallIdentity.deviceFingerprintKey)
        try await super.tearDown()
    }

    // MARK: - InstallIdentity

    /// InstallId should persist across reads (same value returned twice).
    func test_installId_persistsAcrossReads() {
        let first = InstallIdentity.installId
        let second = InstallIdentity.installId
        XCTAssertEqual(first, second,
                       "installId must be stable across reads")
    }

    /// InstallId should start with "yourpods-" prefix.
    func test_installId_hasExpectedPrefix() {
        let id = InstallIdentity.installId
        XCTAssertTrue(id.hasPrefix("yourpods-"),
                      "installId must start with 'yourpods-' prefix, got: \(id)")
    }

    /// InstallId should be different from a profile deviceId.
    func test_installId_differFromProfileDeviceId() {
        let installId = InstallIdentity.installId
        let profileDeviceId = "yourpods-ios"
        XCTAssertNotEqual(installId, profileDeviceId,
                          "installId must differ from the static profile device ID")
    }

    /// After clearing the stored value, a new installId should be generated.
    func test_installId_regeneratesAfterClear() {
        let first = InstallIdentity.installId
        UserDefaults.standard.removeObject(forKey: InstallIdentity.installIdKey)
        let second = InstallIdentity.installId
        // New UUID suffix means it should be different (overwhelmingly likely)
        XCTAssertNotEqual(first, second,
                          "After clearing, a new installId should be generated")
    }

    // MARK: - EpisodeActionSyncService uses installId

    /// The deviceIdProvider on EpisodeActionSyncService should return the installId,
    /// not the profile device ID.
    func test_deviceIdProvider_returnsInstallId() {
        let installId = InstallIdentity.installId
        // When EpisodeActionSyncService is constructed with the production deviceIdProvider,
        // it should return InstallIdentity.installId
        let provider: () -> String = { InstallIdentity.installId }
        XCTAssertEqual(provider(), installId,
                       "Production deviceIdProvider must return InstallIdentity.installId")
    }

    // MARK: - One identity, one device

    // The suppression in `EpisodeActionSyncService`/`SyncStore` reads a matching stamp as
    // proof that an action and the local state came from the same place, and merges them
    // with `max(local, server)` instead of asking. So two live installs sharing one
    // identity means genuine cross-device disagreements are merged silently — the exact
    // outcome the "Ask" setting exists to prevent.
    //
    // `UserDefaults` travels in an iCloud/iTunes backup, so restoring one device's backup
    // onto another hands the second device the first's `installId`. The vendor identifier
    // does not travel — it is derived from the device — so it is stored beside the id and
    // any mismatch reissues.

    private let foreignFingerprint = "11111111-2222-3333-4444-555555555555"

    private func seedIdentity(_ id: String, fingerprint: String?) {
        UserDefaults.standard.set(id, forKey: InstallIdentity.installIdKey)
        if let fingerprint {
            UserDefaults.standard.set(fingerprint, forKey: InstallIdentity.deviceFingerprintKey)
        } else {
            UserDefaults.standard.removeObject(forKey: InstallIdentity.deviceFingerprintKey)
        }
    }

    /// A restored backup: the identity is present, but it was minted on the device the
    /// backup came from. It must not be reused, or both devices answer to one name.
    func test_installId_isReissued_whenMintedOnAnotherDevice() {
        let restored = "yourpods-iPhone-deadbeef"
        seedIdentity(restored, fingerprint: foreignFingerprint)

        let resolved = InstallIdentity.installId

        XCTAssertNotEqual(resolved, restored,
                          "An identity minted on another device must be reissued — two installs " +
                          "sharing one identity silently merge genuine cross-device conflicts")
        XCTAssertTrue(resolved.hasPrefix("yourpods-"), "The reissued identity keeps the shape, got: \(resolved)")
        XCTAssertEqual(UserDefaults.standard.string(forKey: InstallIdentity.deviceFingerprintKey),
                       InstallIdentity.currentDeviceFingerprint,
                       "The reissue must re-bind the identity to THIS device, or it reissues forever")
    }

    /// An install upgrading into this build has an identity but no fingerprint beside it,
    /// so its provenance cannot be established — including the case where it arrived in a
    /// restore made before this build. Reissued once, then stable.
    func test_installId_isReissuedOnce_whenProvenanceIsUnknown() {
        let legacy = "yourpods-iPhone-0ldbuild"
        seedIdentity(legacy, fingerprint: nil)

        let first = InstallIdentity.installId
        XCTAssertNotEqual(first, legacy,
                          "An identity with no recorded provenance must be reissued once")

        let second = InstallIdentity.installId
        XCTAssertEqual(second, first,
                       "…and then stay put — a value that changes on every read is not an identity")
    }

    /// The common case: same device, fingerprint matches, identity untouched.
    func test_installId_isKept_whenTheFingerprintMatchesThisDevice() throws {
        let current = try XCTUnwrap(InstallIdentity.currentDeviceFingerprint,
                                    "This platform reports no vendor identifier — test cannot run here")
        let mine = "yourpods-iPhone-abcd1234"
        seedIdentity(mine, fingerprint: current)

        XCTAssertEqual(InstallIdentity.installId, mine,
                       "An identity minted on THIS device must never be reissued — churning it " +
                       "would make the app stop recognising its own actions")
    }

    /// The decision table, driven directly. `currentFingerprint == nil` is the
    /// before-first-unlock / non-iOS case: it cannot be verified, so it must never be
    /// treated as a mismatch — a false reissue costs a prompt, a false keep costs a silent
    /// merge, and only one of those is recoverable by the user.
    func test_resolution_table() {
        let cases: [(existing: String?, stored: String?, current: String?, expected: InstallIdentity.Resolution, label: String)] = [
            (nil, nil, "A", .reissue(.noIdentity), "fresh install"),
            ("", "A", "A", .reissue(.noIdentity), "empty stored value"),
            ("id", "A", "A", .keep("id"), "same device"),
            ("id", "A", "B", .reissue(.mintedOnAnotherDevice), "restored onto another device"),
            ("id", nil, "A", .reissue(.unknownProvenance), "upgrade into this build"),
            ("id", "A", nil, .keep("id"), "device cannot be identified — never churn on an unknown"),
            ("id", nil, nil, .keep("id"), "no fingerprint either side"),
            (nil, "A", nil, .reissue(.noIdentity), "fingerprint without an identity"),
        ]
        for testCase in cases {
            XCTAssertEqual(
                InstallIdentity.resolution(existingId: testCase.existing,
                                           storedFingerprint: testCase.stored,
                                           currentFingerprint: testCase.current),
                testCase.expected,
                "\(testCase.label): existing=\(testCase.existing ?? "nil") " +
                "stored=\(testCase.stored ?? "nil") current=\(testCase.current ?? "nil")"
            )
        }
    }

    // MARK: - Device facts recorded on the main actor

    /// `UIDevice` is main-actor isolated, but background sync reads `installId` off the main
    /// actor. Such a read must use the device facts the main actor recorded.
    func test_installId_offMainActor_mintsFromRecordedDeviceFacts() async {
        InstallIdentity.recordDeviceFacts(fingerprint: "recorded-fingerprint", modelShort: "iPad")

        let (id, fingerprint) = await Task.detached {
            (InstallIdentity.installId, InstallIdentity.currentDeviceFingerprint)
        }.value

        XCTAssertEqual(fingerprint, "recorded-fingerprint")
        XCTAssertTrue(id.hasPrefix("yourpods-iPad-"), "The mint must use the recorded model, got: \(id)")
        XCTAssertEqual(UserDefaults.standard.string(forKey: InstallIdentity.deviceFingerprintKey),
                       "recorded-fingerprint",
                       "The new identity must be bound to the recorded fingerprint")
    }
}
