import XCTest
@testable import YourPods

/// The chosen sort order is part of a podcast's Listening Profile, so it has to
/// survive the same three trips every other override does: local Codable
/// round-trip, server payload round-trip, and the field-level merge that
/// adopts another device's choice.
///
/// It also has to be *invisible* to a build that predates it. Per-podcast
/// overrides are pushed as a loose dictionary, and an older client stores any
/// key it does not recognise in `serverExtras` and pushes it back — so the key
/// only round-trips if this build's payload naming matches what that path
/// preserves.
final class EpisodeSortOrderSyncTests: XCTestCase {

    // MARK: - hasOverrides

    /// `collectDirtyPodcastSettings` pushes exactly the podcasts whose settings
    /// report `hasOverrides`. A sort order that does not set the flag is chosen
    /// on one device and never leaves it.
    func test_hasOverrides_isTrue_whenOnlyTheSortOrderIsSet() {
        var settings = PodcastSettings()
        XCTAssertFalse(settings.hasOverrides)

        settings.episodeSortOrder = .oldestFirst

        XCTAssertTrue(settings.hasOverrides,
                      "a sort-order-only override must still mark the podcast dirty, or it never syncs")
    }

    // MARK: - Local Codable round-trip

    func test_codableRoundTrip_preservesEverySortOrder() throws {
        for order in EpisodeSortOrder.allCases {
            var settings = PodcastSettings()
            settings.episodeSortOrder = order

            let data = try JSONEncoder().encode(settings)
            let decoded = try JSONDecoder().decode(PodcastSettings.self, from: data)

            XCTAssertEqual(decoded.episodeSortOrder, order, "\(order) did not survive the local round-trip")
        }
    }

    func test_codableRoundTrip_preservesNil() throws {
        let data = try JSONEncoder().encode(PodcastSettings())
        let decoded = try JSONDecoder().decode(PodcastSettings.self, from: data)

        XCTAssertNil(decoded.episodeSortOrder)
    }

    // MARK: - Server payload round-trip

    func test_serverPayloadRoundTrip_preservesEverySortOrder() {
        for order in EpisodeSortOrder.allCases {
            var settings = PodcastSettings()
            settings.episodeSortOrder = order

            let restored = PodcastSettings.fromServerPayload(settings.toServerPayload())

            XCTAssertEqual(restored.episodeSortOrder, order, "\(order) did not survive the server round-trip")
        }
    }

    /// The wire value must be a stable string, not the Swift case name, so
    /// renaming a case here can never silently repoint an already-synced value.
    func test_serverPayload_usesTheDocumentedKeyAndValues() {
        var settings = PodcastSettings()
        settings.episodeSortOrder = .seasonEpisode

        guard case .string(let wire)? = settings.toServerPayload()["episodeSort"] else {
            return XCTFail("episodeSort must be pushed as a string under the key 'episodeSort'")
        }
        XCTAssertEqual(wire, "seasonEpisode")
    }

    func test_serverPayload_omitsTheKey_whenNoOrderIsChosen() {
        XCTAssertNil(PodcastSettings().toServerPayload()["episodeSort"],
                     "an unset override must not be pushed — it would overwrite another device's choice with a default")
    }

    /// A value this build does not know (a future order, or a typo from
    /// another client) must not be adopted as a bogus case, and must not be
    /// dropped either — `serverExtras` is what keeps other platforms' data
    /// alive through this device.
    func test_unknownSortValue_isIgnoredLocallyButPreservedForRoundTrip() {
        let restored = PodcastSettings.fromServerPayload(["episodeSort": .string("byDuration")])

        XCTAssertNil(restored.episodeSortOrder, "an unrecognised order must not decode into a real case")
        guard case .string(let wire)? = restored.toServerPayload()["episodeSort"] else {
            return XCTFail("an unrecognised order must survive the round-trip so the device that set it keeps it")
        }
        XCTAssertEqual(wire, "byDuration")
    }

    // MARK: - Field-level merge

    func test_merge_adoptsTheServerOrder_whenThisDeviceHasNotChosen() {
        var server = PodcastSettings()
        server.episodeSortOrder = .oldestFirst

        let merged = PodcastSettings().merging(serverSettings: server)

        XCTAssertEqual(merged.episodeSortOrder, .oldestFirst)
    }

    func test_merge_keepsTheLocalOrder_whenThisDeviceHasChosen() {
        var local = PodcastSettings()
        local.episodeSortOrder = .seasonEpisode
        var server = PodcastSettings()
        server.episodeSortOrder = .oldestFirst

        XCTAssertEqual(local.merging(serverSettings: server).episodeSortOrder, .seasonEpisode,
                       "the local value was just pushed — the server copy is the older one")
    }
}
