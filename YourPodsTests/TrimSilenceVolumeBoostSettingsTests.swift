import XCTest
@testable import YourPods

/// Promotion of `trimSilence` and `volumeBoost` from `serverExtras` passthrough
/// to modelled per-podcast properties.
///
/// **Wire type is boolean, settled against production** (2026-08-23): a query
/// over both scopes returned `global/trimSilence boolean` and
/// `global/volumeBoost boolean` and **zero** `number` rows. Earlier fixtures in
/// this repo encoded `.double(1.5)`, which was an assumption its author never
/// verified — a fixture is evidence about its author, not about prod. The
/// numeric decode below is kept anyway, but as a *totality* property: a client
/// that hard-fails on an unexpected JSON type is a bad client. It is **not**
/// evidence about the wire, and must not be cited as such.
///
/// Also settled by that query: **zero per-podcast rows exist** for either key, so
/// promotion has only global-scope data to stay compatible with, and the
/// "stale per-podcast extras" migration wrinkle does not exist.
///
/// The contract rows these keys share with `voiceBoost` and `normalizeLoudness` (no extras copy,
/// synced-key membership, decode totality, push, explicit-null clear, merge, Codable) run over all four
/// keys in `VoiceBoostNormalizeSettingsTests.overrideKeys`.
final class TrimSilenceVolumeBoostSettingsTests: XCTestCase {

    // MARK: - Promotion: the keys become properties, not extras

    func test_fromServerPayload_promotesBothKeysToProperties() {
        let settings = PodcastSettings.fromServerPayload([
            "trimSilence": .bool(true),
            "volumeBoost": .bool(true)
        ])
        XCTAssertEqual(settings.trimSilence, true)
        XCTAssertEqual(settings.volumeBoost, true)
    }

    func test_decodesFalse_asAnExplicitOverride_notAsAbsence() {
        let settings = PodcastSettings.fromServerPayload(["trimSilence": .bool(false)])
        XCTAssertEqual(settings.trimSilence, false,
                       "an explicit off is a choice, and must not collapse to nil/inherit")
    }

    // MARK: - Push

    func test_toServerPayload_includesBothKeys_whenSet() {
        var settings = PodcastSettings()
        settings.trimSilence = true
        settings.volumeBoost = false
        let payload = settings.toServerPayload()
        XCTAssertEqual(payload["trimSilence"], .bool(true))
        XCTAssertEqual(payload["volumeBoost"], .bool(false),
                       "an explicit off must be sent, not omitted — omission means inherit")
    }

    // MARK: - Overrides

    func test_hasOverrides_isTrue_whenOnlyTrimSilenceIsSet() {
        var settings = PodcastSettings()
        XCTAssertFalse(settings.hasOverrides)
        settings.trimSilence = true
        XCTAssertTrue(settings.hasOverrides,
                      "or the settings sheet reports 'no overrides' while one is set")
    }
}
