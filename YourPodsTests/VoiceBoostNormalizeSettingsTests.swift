import SwiftData
import XCTest
@testable import YourPods

/// `voiceBoost` and `normalizeLoudness` as settings: per-podcast
/// overrides over a global default, stored, synced and cleared exactly the way
/// `volumeBoost` and `trimSilence` are — plus the resolution that turns them into
/// what the tap does for the incoming episode, and the controls that set them.
///
/// Wire contract, mirrored from the sync contract (which binds the older
/// pair): both keys are plain `Bool` at global scope and tri-state `Bool?` at
/// per-podcast scope, where absent means *inherit the global*, never *off*. Both
/// are in `PodcastSettings.syncedWireKeys`, so a reset to Global Setting is an
/// explicit `null` rather than an omission the additive merge would ignore.
final class VoiceBoostNormalizeSettingsTests: XCTestCase {

    private static let newKeys = ["voiceBoost", "normalizeLoudness"]

    /// Every per-podcast audio-effect override: the two keys above plus `trimSilence` and
    /// `volumeBoost`, which share their contract. The per-podcast rows below run over all four.
    /// Computed, not stored: a key path is not `Sendable`, so a stored static table would not compile.
    private static var overrideKeys: [(key: String, path: WritableKeyPath<PodcastSettings, Bool?>)] {
        [
            ("trimSilence", \.trimSilence),
            ("volumeBoost", \.volumeBoost),
            ("voiceBoost", \.voiceBoost),
            ("normalizeLoudness", \.normalizeLoudness),
        ]
    }

    // MARK: - Per-podcast: modelled properties, not extras

    func test_fromServerPayload_readsBothKeysIntoProperties() {
        let settings = PodcastSettings.fromServerPayload(["voiceBoost": .bool(true), "normalizeLoudness": .bool(true)])
        XCTAssertEqual(settings.voiceBoost, true)
        XCTAssertEqual(settings.normalizeLoudness, true)
    }

    /// The trap this repo has hit before: a modelled key missing from
    /// `syncedWireKeys` is banked in `serverExtras` as well, and the copies diverge.
    func test_fromServerPayload_doesNotAlsoBankThemInServerExtras() {
        for (key, path) in Self.overrideKeys {
            for value in [true, false] {
                let settings = PodcastSettings.fromServerPayload([key: .bool(value)])
                XCTAssertEqual(settings[keyPath: path], value, key)
                XCTAssertNil(settings.serverExtras[key], "\(key) rides serverExtras as well as its property — the copies will diverge")
            }
        }
    }

    /// Membership is what makes a reset clearable (`PodcastSettingsPushPayload`
    /// only nulls `clearable` keys) — without it, Global Setting never reaches the server.
    func test_bothKeys_areInSyncedWireKeys() {
        for (key, _) in Self.overrideKeys {
            XCTAssertTrue(PodcastSettings.syncedWireKeys.contains(key), key)
        }
    }

    func test_anExplicitFalse_isAnOverride_notAbsence() {
        let settings = PodcastSettings.fromServerPayload(["voiceBoost": .bool(false), "normalizeLoudness": .bool(false)])
        XCTAssertEqual(settings.voiceBoost, false, "an explicit off must not collapse to nil/inherit")
        XCTAssertEqual(settings.normalizeLoudness, false)
    }

    /// Absent means inherit. A client that read absence as `false`
    /// would switch the feature off for every podcast the user never touched.
    func test_absentKeys_decodeAsInherit() {
        let settings = PodcastSettings.fromServerPayload(["skipIntroSec": .int(15)])
        XCTAssertNil(settings.voiceBoost)
        XCTAssertNil(settings.normalizeLoudness)
    }

    /// EDGE: totality across JSON types, as `decodeFlag` gives `volumeBoost`.
    /// A robustness property of the reader only — the wire is Bool.
    func test_EDGE_decodeIsTotal_acrossUnexpectedJSONTypes() {
        let cases: [(AnyCodableValue, Bool?)] = [
            (.bool(true), true), (.bool(false), false),
            (.int(1), true), (.int(0), false),
            (.double(0.5), true), (.double(1.5), true), (.double(0), false),
            (.string("true"), nil), (.null, nil),
        ]
        for (key, path) in Self.overrideKeys {
            for (value, expected) in cases {
                let settings = PodcastSettings.fromServerPayload([key: value])
                XCTAssertEqual(settings[keyPath: path], expected, "\(key) decoding \(value)")
            }
        }
    }

    // MARK: - Per-podcast: push

    func test_toServerPayload_writesBothKeysAsBooleans_whenSet() {
        var settings = PodcastSettings()
        settings.voiceBoost = true
        settings.normalizeLoudness = false
        let payload = settings.toServerPayload()
        XCTAssertEqual(payload["voiceBoost"], .bool(true))
        XCTAssertEqual(payload["normalizeLoudness"], .bool(false), "an explicit off is sent — omission means inherit")
    }

    func test_toServerPayload_omitsBothKeys_whenUnset() {
        let payload = PodcastSettings().toServerPayload()
        for (key, _) in Self.overrideKeys { XCTAssertNil(payload[key], key) }
    }

    /// A device that carried either key in `serverExtras` before this build
    /// modelled it must not let that stale copy beat the user's new choice.
    func test_toServerPayload_theProperty_beatsAStaleServerExtrasEntry() {
        for (key, path) in Self.overrideKeys {
            var settings = PodcastSettings()
            settings[keyPath: path] = true
            settings.serverExtras[key] = .bool(false)   // pre-promotion residue
            XCTAssertEqual(settings.toServerPayload()[key], .bool(true),
                           "\(key): the modelled property is the source of truth once it exists")
        }
    }

    /// Choosing Global Setting must actually clear server-side: an explicit null,
    /// the same path `volumeBoost` takes.
    func test_forPush_sendsExplicitNull_whenAnOverrideIsCleared() {
        let payload = PodcastSettingsPushPayload.forPush(
            current: PodcastSettings().toServerPayload(),
            lastPushed: Dictionary(uniqueKeysWithValues: Self.overrideKeys.map { ($0.key, AnyCodableValue.bool(true)) }),
            clearable: PodcastSettings.syncedWireKeys)
        for (key, _) in Self.overrideKeys {
            XCTAssertEqual(payload[key], .null, "\(key): clearing by omission leaves the old value on the server")
        }
    }

    // MARK: - Per-podcast: merge

    func test_merging_adoptsTheServerValue_whenLocalIsUnset() {
        for (key, path) in Self.overrideKeys {
            for value in [true, false] {
                var server = PodcastSettings()
                server[keyPath: path] = value
                let merged = PodcastSettings().merging(serverSettings: server)
                XCTAssertEqual(merged[keyPath: path], value, "\(key): cross-device adoption")
            }
        }
    }

    func test_merging_keepsTheLocalValue_whenBothAreSet() {
        for (key, path) in Self.overrideKeys {
            for value in [true, false] {
                var local = PodcastSettings(); local[keyPath: path] = value
                var server = PodcastSettings(); server[keyPath: path] = !value
                XCTAssertEqual(local.merging(serverSettings: server)[keyPath: path], value,
                               "\(key): local non-nil was just pushed and wins")
            }
        }
    }

    // MARK: - Per-podcast: overrides and storage

    func test_hasOverrides_isTrue_whenOnlyOneNewKeyIsSet() {
        for key in Self.newKeys {
            var settings = PodcastSettings()
            if key == "voiceBoost" { settings.voiceBoost = false } else { settings.normalizeLoudness = false }
            XCTAssertTrue(settings.hasOverrides, "\(key) set, and the sheet would report no overrides")
        }
    }

    func test_roundTripsThroughCodable() throws {
        for (key, path) in Self.overrideKeys {
            for value in [true, false] {
                var settings = PodcastSettings()
                settings[keyPath: path] = value
                let decoded = try JSONDecoder().decode(PodcastSettings.self, from: try JSONEncoder().encode(settings))
                XCTAssertEqual(decoded[keyPath: path], value, key)
            }
        }
    }

    /// Every installed device has per-podcast blobs written before these keys
    /// existed. They must decode, with both keys inheriting.
    func test_aBlobWrittenBeforeTheseKeysExisted_decodesThemAsInherit() throws {
        let old = #"{"volumeBoost":true,"trimSilence":false,"skipIntroSeconds":30}"#.data(using: .utf8)!
        let decoded = try JSONDecoder().decode(PodcastSettings.self, from: old)
        XCTAssertNil(decoded.voiceBoost)
        XCTAssertNil(decoded.normalizeLoudness)
        XCTAssertEqual(decoded.volumeBoost, true, "and nothing already there is disturbed")
        XCTAssertEqual(decoded.skipIntroSeconds, 30)
    }

    // MARK: - Global default

    func test_globalDefaults_areOff_onAFreshInstall() {
        let settings = SettingsManager(defaults: Self.isolatedDefaults())
        XCTAssertFalse(settings.voiceBoostEnabled)
        XCTAssertFalse(settings.normalizeLoudnessEnabled)
    }

    func test_globalValues_persist() {
        let defaults = Self.isolatedDefaults()
        let settings = SettingsManager(defaults: defaults)
        settings.voiceBoostEnabled = true
        settings.normalizeLoudnessEnabled = true
        let reread = SettingsManager(defaults: defaults)
        XCTAssertTrue(reread.voiceBoostEnabled)
        XCTAssertTrue(reread.normalizeLoudnessEnabled)
    }

    /// Always present, like `volumeBoost` — the three-way merge iterates the local
    /// payload's keys, so a key missing here is never adopted from the server either.
    func test_asProfilePayload_alwaysCarriesBothKeys_asBooleans() {
        let settings = SettingsManager(defaults: Self.isolatedDefaults())
        XCTAssertEqual(settings.asProfilePayload()["voiceBoost"], .bool(false))
        XCTAssertEqual(settings.asProfilePayload()["normalizeLoudness"], .bool(false))
        settings.voiceBoostEnabled = true
        settings.normalizeLoudnessEnabled = true
        XCTAssertEqual(settings.asProfilePayload()["voiceBoost"], .bool(true))
        XCTAssertEqual(settings.asProfilePayload()["normalizeLoudness"], .bool(true))
    }

    /// A device at the factory default adopts what another device chose rather
    /// than shouting its own `false` over it.
    func test_aDeviceAtTheDefault_adoptsTheServerValue_ratherThanPushingItsOwn() {
        let settings = SettingsManager(defaults: Self.isolatedDefaults())
        let profile = "adopt_\(UUID().uuidString)"
        let push = settings.applyFromProfileConfirmingPush(
            ProProfileSettings(profileName: profile,
                               payload: ["voiceBoost": .bool(true), "normalizeLoudness": .bool(true)], updatedAt: nil),
            profileName: profile)
        XCTAssertTrue(settings.voiceBoostEnabled)
        XCTAssertTrue(settings.normalizeLoudnessEnabled)
        for key in Self.newKeys { XCTAssertNil(push[key], "\(key) was pushed back over the value just adopted") }
    }

    /// Steady state, both directions: a local change is pushed (sparse), a remote
    /// change to an untouched key is adopted.
    func test_threeWayMerge_pushesALocalChange_andAdoptsARemoteOne() {
        let settings = SettingsManager(defaults: Self.isolatedDefaults())
        let profile = "steady_\(UUID().uuidString)"
        func reconcile(_ remote: [String: AnyCodableValue]) -> [String: AnyCodableValue] {
            settings.applyFromProfileConfirmingPush(
                ProProfileSettings(profileName: profile, payload: remote, updatedAt: nil), profileName: profile)
        }
        _ = reconcile(["voiceBoost": .bool(false), "normalizeLoudness": .bool(false)])   // seeds the base

        settings.voiceBoostEnabled = true
        let push = reconcile(["voiceBoost": .bool(false), "normalizeLoudness": .bool(true)])
        XCTAssertEqual(push["voiceBoost"], .bool(true), "the local change must go out")
        XCTAssertNil(push["normalizeLoudness"], "an untouched key is not pushed")
        XCTAssertTrue(settings.normalizeLoudnessEnabled, "…and the remote change to it is adopted")
    }

    // MARK: - Upgrade: a key this device's merge base has never seen

    /// The profile base a device recorded before a key existed: everything it
    /// knew then, and no entry at all for the keys it did not.
    private static func recordBase(without keys: [String], for settings: SettingsManager,
                                   defaults: UserDefaults, profile: String,
                                   server: [String: AnyCodableValue]) throws {
        _ = settings.applyFromProfileConfirmingPush(
            ProProfileSettings(profileName: profile, payload: server, updatedAt: nil), profileName: profile)
        let baseKey = "proSettingsBase_\(profile)"
        var base = try JSONDecoder().decode([String: AnyCodableValue].self,
                                            from: try XCTUnwrap(defaults.data(forKey: baseKey)))
        for key in keys { XCTAssertNotNil(base.removeValue(forKey: key), "precondition: \(key) was in the base") }
        defaults.set(try JSONEncoder().encode(base), forKey: baseKey)
    }

    private static func reconcile(_ settings: SettingsManager, _ server: [String: AnyCodableValue],
                                  _ profile: String) -> [String: AnyCodableValue] {
        settings.applyFromProfileConfirmingPush(
            ProProfileSettings(profileName: profile, payload: server, updatedAt: nil), profileName: profile)
    }

    /// Scenario, under Keep This Device's (`.deviceWins`): device A, already on
    /// this build, turns Voice Boost on and pushes it. Device B then upgrades —
    /// its base predates both keys — and syncs.
    ///
    /// Before the fix B read "false, no base" as a local edit, met A's `true` as a
    /// conflict, won it, and pushed `false` over A's choice; and it pushed
    /// `normalizeLoudness: false`, a value nobody chose, to a server that had none.
    /// A key still at its factory default with no base entry is untouched: B
    /// adopts the server and says nothing — the same rule the layout keys use.
    func test_Scenario_upgradeUnderDeviceWins_adoptsAnotherDevicesChoice_andPushesNothingUntouched() throws {
        let profile = "upgrade_\(UUID().uuidString)"
        let defaults = Self.isolatedDefaults()
        let b = SettingsManager(defaults: defaults)
        b.syncConflictStrategy = .deviceWins
        var server = b.asProfilePayload()
        for key in Self.newKeys { server.removeValue(forKey: key) }   // the row as build-43 devices left it
        try Self.recordBase(without: Self.newKeys, for: b, defaults: defaults, profile: profile, server: server)

        server["voiceBoost"] = .bool(true)                              // device A's push

        let push = Self.reconcile(b, server, profile)
        XCTAssertTrue(b.voiceBoostEnabled, "B must adopt A's Voice Boost")
        XCTAssertNil(push["voiceBoost"], "B pushed its untouched default over A's choice")
        XCTAssertNil(push["normalizeLoudness"], "B pushed a default nobody chose to a server that had none")
        XCTAssertFalse(b.normalizeLoudnessEnabled)

        // Deliberate changes on B still go out — explicitly off over A's on, and on.
        b.voiceBoostEnabled = false
        b.normalizeLoudnessEnabled = true
        let second = Self.reconcile(b, server, profile)
        XCTAssertEqual(second["voiceBoost"], .bool(false), "an explicit off on B must be pushed")
        XCTAssertEqual(second["normalizeLoudness"], .bool(true), "an explicit on on B must be pushed")
    }

    /// A deliberate choice made before the first sync after upgrading is still a
    /// choice: only a key sitting AT its factory default reads as untouched.
    func test_upgrade_aDeliberateOnBeforeTheFirstSync_isPushed_evenAgainstAServerOff() throws {
        let profile = "upgradeOn_\(UUID().uuidString)"
        let defaults = Self.isolatedDefaults()
        let b = SettingsManager(defaults: defaults)
        b.syncConflictStrategy = .deviceWins
        var server = b.asProfilePayload()
        for key in Self.newKeys { server.removeValue(forKey: key) }
        try Self.recordBase(without: Self.newKeys, for: b, defaults: defaults, profile: profile, server: server)

        server["voiceBoost"] = .bool(false)          // A set it off explicitly
        b.voiceBoostEnabled = true
        b.normalizeLoudnessEnabled = true
        let push = Self.reconcile(b, server, profile)
        XCTAssertEqual(push["voiceBoost"], .bool(true), "Keep This Device's: B's deliberate on wins the conflict")
        XCTAssertEqual(push["normalizeLoudness"], .bool(true))
    }

    /// Generalised, not special-cased: every global Bool key with a registered
    /// factory default follows the rule, so the next key added inherits it.
    /// `trimSilence`/`volumeBoost` stand in for "the pair added one release
    /// earlier" — a device whose base predates them had the same bug.
    func test_upgrade_everyBoolKeyAtItsDefault_withNoBaseEntry_adoptsRatherThanPushes() throws {
        for key in ["trimSilence", "volumeBoost"] {
            let profile = "upgradeBool_\(key)_\(UUID().uuidString)"
            let defaults = Self.isolatedDefaults()
            let b = SettingsManager(defaults: defaults)
            b.syncConflictStrategy = .deviceWins
            var server = b.asProfilePayload()
            server.removeValue(forKey: key)
            try Self.recordBase(without: [key], for: b, defaults: defaults, profile: profile, server: server)

            server[key] = .bool(true)
            let push = Self.reconcile(b, server, profile)
            XCTAssertNil(push[key], "\(key): an untouched default was pushed over another device's choice")
            XCTAssertEqual(b.asProfilePayload()[key], .bool(true), "\(key): the server's value was not adopted")
        }
    }

    // MARK: - Per-podcast: an older build's echo of a key it could not model

    /// A build that did not model `voiceBoost` stored a server value for it in
    /// `serverExtras` and echoed it back on every push. After upgrading, that copy
    /// is stale by construction — the server row is the truth — so it must not
    /// survive decoding, while genuinely unknown keys still do.
    func test_decodingABlobCarryingAnOlderBuildsEcho_dropsTheEcho_andKeepsOtherExtras() throws {
        let blob = #"{"skipIntroSeconds":30,"serverExtras":{"voiceBoost":true,"normalizeLoudness":false,"proxyPlayback":true}}"#
        let decoded = try JSONDecoder().decode(PodcastSettings.self, from: Data(blob.utf8))
        XCTAssertNil(decoded.serverExtras["voiceBoost"])
        XCTAssertNil(decoded.serverExtras["normalizeLoudness"])
        XCTAssertEqual(decoded.serverExtras["proxyPlayback"], .bool(true), "another platform's key must still round-trip")
        XCTAssertNil(decoded.voiceBoost, "an echo is not this device's choice — the property stays inherit")
    }

    /// Wherever the echo lives, it never reaches the wire as if it were a choice.
    func test_toServerPayload_neverSendsAnOlderBuildsEcho() {
        var settings = PodcastSettings()
        settings.skipIntroSeconds = 30
        settings.serverExtras["voiceBoost"] = .bool(true)
        settings.serverExtras["normalizeLoudness"] = .bool(true)
        settings.serverExtras["proxyPlayback"] = .bool(true)
        let payload = settings.toServerPayload()
        XCTAssertNil(payload["voiceBoost"])
        XCTAssertNil(payload["normalizeLoudness"])
        XCTAssertEqual(payload["proxyPlayback"], .bool(true))
    }

    // MARK: - Resolution for the incoming episode

    /// Per-podcast override wins; nil inherits the global — for every effect,
    /// including the two that already existed, since they now share one resolver.
    func test_resolve_perPodcastOverrideWins_andNilInheritsTheGlobal() {
        let globalOn = AudioEffectSelection(trimSilence: true, volumeBoost: true, voiceBoost: true, normalizeLoudness: true)
        let globalOff = AudioEffectSelection()

        XCTAssertEqual(AudioEffectSelection.resolve(podcast: PodcastSettings(), global: globalOn), globalOn,
                       "a podcast with no overrides inherits every global")
        XCTAssertEqual(AudioEffectSelection.resolve(podcast: PodcastSettings(), global: globalOff), globalOff)

        var allOff = PodcastSettings()
        allOff.trimSilence = false; allOff.volumeBoost = false; allOff.voiceBoost = false; allOff.normalizeLoudness = false
        XCTAssertEqual(AudioEffectSelection.resolve(podcast: allOff, global: globalOn), globalOff,
                       "an explicit per-podcast off beats a global on")

        var onlyNew = PodcastSettings()
        onlyNew.voiceBoost = true; onlyNew.normalizeLoudness = true
        XCTAssertEqual(AudioEffectSelection.resolve(podcast: onlyNew, global: globalOff),
                       AudioEffectSelection(voiceBoost: true, normalizeLoudness: true))
    }

    func test_globalAudioEffects_readsTheFourGlobalDefaults() {
        let settings = SettingsManager(defaults: Self.isolatedDefaults())
        settings.voiceBoostEnabled = true
        settings.normalizeLoudnessEnabled = true
        XCTAssertEqual(settings.globalAudioEffects, AudioEffectSelection(voiceBoost: true, normalizeLoudness: true))
    }

    /// The resolved choice reaches the tap's parameter block, which the render
    /// thread reads. Stopping one step short of this is how the placebo shipped.
    @MainActor
    func test_applyAudioEffects_writesEveryEffectIntoTheTap() {
        let manager = AudioManager()
        manager.applyAudioEffects(AudioEffectSelection(volumeBoost: true, voiceBoost: true, normalizeLoudness: true))
        XCTAssertEqual(manager.audioEffects.parameters.voiceBoostEnabled, 1)
        XCTAssertEqual(manager.audioEffects.parameters.normalizeLoudnessEnabled, 1)
        XCTAssertEqual(manager.audioEffects.parameters.volumeBoostEnabled, 1)
        manager.applyAudioEffects(AudioEffectSelection())
        XCTAssertEqual(manager.audioEffects.parameters.voiceBoostEnabled, 0)
        XCTAssertEqual(manager.audioEffects.parameters.normalizeLoudnessEnabled, 0)
    }

    // MARK: - Controls: placement, VoiceOver, catalog

    /// Next to Volume Boost in Settings → Playback, before the skip controls, each
    /// with a VoiceOver label, hint and value.
    func test_settingsView_placesBothToggles_nextToVolumeBoost_withLabelHintAndValue() throws {
        let source = try Self.source("YourPods/YourPods/Views/SettingsView.swift")
        let volume = try XCTUnwrap(source.range(of: "get: { settings.volumeBoostEnabled }"))
        let voice = try XCTUnwrap(source.range(of: "get: { settings.voiceBoostEnabled }"), "no Voice Boost toggle in Settings")
        let normalize = try XCTUnwrap(source.range(of: "get: { settings.normalizeLoudnessEnabled }"), "no Normalize Loudness toggle in Settings")
        let skip = try XCTUnwrap(source.range(of: "SkipDurationPicker(", range: volume.upperBound..<source.endIndex))
        XCTAssertTrue(volume.lowerBound < voice.lowerBound && voice.lowerBound < normalize.lowerBound
                      && normalize.lowerBound < skip.lowerBound,
                      "both toggles belong directly after Volume Boost, before the skip controls")
        for binding in [voice, normalize] {
            Self.assertAccessible(Self.control(in: source, after: binding, endingAt: ["Toggle(", "SkipDurationPicker("]))
        }
    }

    func test_podcastSettingsSheet_placesBothPickers_nextToVolumeBoost_withLabelHintAndValue() throws {
        let source = try Self.source("YourPods/YourPods/Views/Components/PodcastSettingsSheet.swift")
        let volume = try XCTUnwrap(source.range(of: "get: { podcast.effectiveSettings.volumeBoost }"))
        let voice = try XCTUnwrap(source.range(of: "get: { podcast.effectiveSettings.voiceBoost }"), "no per-podcast Voice Boost picker")
        let normalize = try XCTUnwrap(source.range(of: "get: { podcast.effectiveSettings.normalizeLoudness }"), "no per-podcast Normalize picker")
        let sectionEnd = try XCTUnwrap(source.range(of: "} header:", range: volume.upperBound..<source.endIndex))
        XCTAssertTrue(volume.lowerBound < voice.lowerBound && voice.lowerBound < normalize.lowerBound
                      && normalize.lowerBound < sectionEnd.lowerBound,
                      "both pickers belong directly after Volume Boost, in the same Playback section")
        for binding in [voice, normalize] {
            Self.assertAccessible(Self.control(in: source, after: binding, endingAt: ["Picker(", "} header:"]))
        }
    }

    /// Both directions for this feature's namespace: every `audio.voiceBoost.*` /
    /// `audio.normalize.*` key the views use is in the catalog, translated into all
    /// five languages; and nothing in that namespace sits in the catalog unused.
    /// (The repo-wide guards only check code → catalog.)
    func test_everyNewKey_isTranslated_andNoneIsOrphaned() throws {
        let used = try Set(["YourPods/YourPods/Views/SettingsView.swift",
                            "YourPods/YourPods/Views/Components/PodcastSettingsSheet.swift"]
            .flatMap { Self.featureKeys(in: try Self.source($0)) })
        XCTAssertGreaterThanOrEqual(used.count, 10, "the views should carry this feature's copy — found \(used.sorted())")

        let catalogData = try Data(contentsOf: Self.repoRoot().appendingPathComponent("YourPods/YourPods/Localizable.xcstrings"))
        let catalog = try XCTUnwrap(try JSONSerialization.jsonObject(with: catalogData) as? [String: Any])
        let strings = try XCTUnwrap(catalog["strings"] as? [String: Any])
        let inCatalog = Set(strings.keys.filter { $0.hasPrefix("audio.voiceBoost.") || $0.hasPrefix("audio.normalize.") })

        XCTAssertEqual(inCatalog.subtracting(used), [], "catalog keys nothing uses")
        for key in used.sorted() {
            let entry = strings[key] as? [String: Any]
            XCTAssertFalse(((entry?["comment"] as? String) ?? "").isEmpty, "\(key) has no translator comment")
            let localizations = entry?["localizations"] as? [String: Any] ?? [:]
            for language in ["en", "de", "es", "fr", "it", "nl"] {
                let unit = (localizations[language] as? [String: Any])?["stringUnit"] as? [String: Any]
                XCTAssertFalse(((unit?["value"] as? String) ?? "").isEmpty, "\(key) has no \(language)")
            }
        }
    }

    // MARK: - Helpers

    private static func isolatedDefaults() -> UserDefaults {
        let suite = "VoiceBoostNormalizeSettingsTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defaults.removePersistentDomain(forName: suite)
        return defaults
    }

    private static func repoRoot() -> URL {
        var root = URL(fileURLWithPath: #filePath)
        root.deleteLastPathComponent()
        root.deleteLastPathComponent()
        return root
    }

    private static func source(_ relativePath: String) throws -> String {
        let text = try String(contentsOf: repoRoot().appendingPathComponent(relativePath), encoding: .utf8)
        XCTAssertGreaterThan(text.count, 2_000, "\(relativePath) did not load — this scan is misrooted")
        return text
    }

    /// The source of one control: from its binding to the next control.
    private static func control(in source: String, after binding: Range<String.Index>, endingAt markers: [String]) -> String {
        let rest = source[binding.upperBound...]
        let end = markers.compactMap { rest.range(of: $0)?.lowerBound }.min() ?? rest.endIndex
        return String(rest[..<end])
    }

    private static func assertAccessible(_ control: String, file: StaticString = #filePath, line: UInt = #line) {
        for modifier in [".accessibilityLabel(", ".accessibilityHint(", ".accessibilityValue("] {
            XCTAssertTrue(control.contains(modifier), "control is missing \(modifier)", file: file, line: line)
        }
    }

    private static func featureKeys(in source: String) -> [String] {
        let pattern = try! NSRegularExpression(pattern: #""(audio\.(?:voiceBoost|normalize)\.[A-Za-z0-9.]+)""#)
        let range = NSRange(source.startIndex..., in: source)
        return pattern.matches(in: source, range: range).compactMap { match in
            Range(match.range(at: 1), in: source).map { String(source[$0]) }
        }
    }
}

// MARK: - Per-podcast upgrade: the confirmed-push record an older build left

/// The per-podcast half of the upgrade rule: a key this device never set is never
/// pushed — neither as a value nor as a clear — and the server's value is adopted.
///
/// Per podcast, "at its factory default" means `nil` (inherit), and `nil` is never
/// written, so the only way an untouched `voiceBoost` could reach the wire is
/// through what an OLDER build left behind. A build that did not model the key
/// carried another device's value in `serverExtras`, echoed it on every push, and
/// recorded it in the confirmed-push record (`proPodcastSettingsBase_*`) like any
/// other key it sent. After upgrading, the echo would push a stale value, and the
/// record — "I pushed voiceBoost last time, and it is unset now" — would make
/// `PodcastSettingsPushPayload` send a null that DELETES the other device's
/// choice. Neither is something this device's user did.
@MainActor
final class VoiceBoostNormalizePerPodcastUpgradeTests: XCTestCase {

    private var container: ModelContainer!
    private var context: ModelContext!
    private var manager: PodcastManager!
    private let profileName = "voiceBoostUpgrade"
    private var recordKey: String { "proPodcastSettingsBase_\(profileName)" }
    private var promotionsKey: String { "proPodcastSettingsBasePromotions_\(profileName)" }

    override func setUp() async throws {
        try await super.setUp()
        UserDefaults.standard.removeObject(forKey: recordKey)
        UserDefaults.standard.removeObject(forKey: promotionsKey)
        container = try ModelContainer(for: Podcast.self, Episode.self,
                                       configurations: ModelConfiguration(isStoredInMemoryOnly: true))
        context = container.mainContext
        manager = PodcastManager(modelContext: context)
    }

    override func tearDown() async throws {
        UserDefaults.standard.removeObject(forKey: recordKey)
        UserDefaults.standard.removeObject(forKey: promotionsKey)
        manager = nil
        context = nil
        container = nil
        try await super.tearDown()
    }

    /// What a build-43 device recorded after pushing a payload that echoed
    /// `voiceBoost`/`normalizeLoudness` out of `serverExtras`.
    private func recordAsAnOlderBuild(_ keys: [String], for url: String) throws {
        UserDefaults.standard.set(try JSONEncoder().encode([url: keys]), forKey: recordKey)
    }

    @discardableResult
    private func makeSubscribedPodcast(url: String = "https://example.com/feed") -> Podcast {
        let podcast = Podcast(url: url, title: "Test Pod")
        context.insert(podcast)
        manager.subscriptions.append(podcast)
        return podcast
    }

    private func onlyPayload() -> [String: AnyCodableValue]? {
        manager.collectDirtyPodcastSettings(profileName: profileName).first?.payload
    }

    /// The upgrade itself: the echo still in extras, the record naming the keys.
    func test_Scenario_upgrade_pushesNeitherTheStaleEchoNorAClear() throws {
        let podcast = makeSubscribedPodcast()
        podcast.effectiveSettings.skipIntroSeconds = 30
        podcast.effectiveSettings.serverExtras["voiceBoost"] = .bool(true)
        podcast.effectiveSettings.serverExtras["normalizeLoudness"] = .bool(false)
        try recordAsAnOlderBuild(["skipIntroSec", "voiceBoost", "normalizeLoudness"], for: podcast.url)

        let payload = onlyPayload()
        XCTAssertEqual(payload?["skipIntroSec"], .int(30), "precondition: the podcast is still pushed")
        XCTAssertNil(payload?["voiceBoost"], "an older build's echo went out as if this device had chosen it")
        XCTAssertNil(payload?["normalizeLoudness"])
    }

    /// Same record, echo already gone from extras: the danger is a null, which
    /// deletes the other device's choice from the server.
    func test_upgrade_anOlderBuildsRecord_doesNotBecomeAClear() throws {
        let podcast = makeSubscribedPodcast()
        podcast.effectiveSettings.skipIntroSeconds = 30
        try recordAsAnOlderBuild(["skipIntroSec", "voiceBoost", "normalizeLoudness"], for: podcast.url)

        let payload = onlyPayload()
        XCTAssertNil(payload?["voiceBoost"], "a null here deletes another device's Voice Boost from the server")
        XCTAssertNil(payload?["normalizeLoudness"])
    }

    /// …and B adopts what the server holds.
    func test_upgrade_theServersValue_isAdoptedOnPull() {
        let podcast = makeSubscribedPodcast()
        podcast.effectiveSettings.skipIntroSeconds = 30
        manager.applyPerPodcastOverridesFromServer([
            ProPodcastSetting(podcastUrl: podcast.url,
                              payload: ["skipIntroSec": .int(30), "voiceBoost": .bool(true)],
                              settings: nil, updatedAt: nil)
        ])
        XCTAssertEqual(podcast.effectiveSettings.voiceBoost, true)
        XCTAssertNil(podcast.effectiveSettings.normalizeLoudness, "a key the server does not hold stays inherit")
    }

    /// The record is forgotten once, at upgrade — not forever. A choice made on
    /// this build and then reset to Global Setting still reaches the server as a clear.
    func test_aClearMadeOnThisBuild_stillSendsANull() throws {
        let podcast = makeSubscribedPodcast()
        podcast.effectiveSettings.skipIntroSeconds = 30
        try recordAsAnOlderBuild(["skipIntroSec", "voiceBoost"], for: podcast.url)
        _ = onlyPayload()                                     // first sync after upgrading

        podcast.effectiveSettings.voiceBoost = true
        manager.commitPodcastSettingsPush(manager.collectDirtyPodcastSettings(profileName: profileName),
                                          profileName: profileName)
        podcast.effectiveSettings.voiceBoost = nil            // back to Global Setting

        XCTAssertEqual(onlyPayload()?["voiceBoost"], .null,
                       "a reset this device's user made must still clear the server")
    }
}
