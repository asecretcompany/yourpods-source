import XCTest
@testable import YourPods

/// `translateTargetLanguage` (absent until the listener picks; any stored value is a pick, whatever wrote it) and
/// `translateAuto` (Bool, default false; only a JSON true turns it on). Unknown values are kept, never rewritten.
///
/// Both keys are rows of `SettingsManager.omittedUntilPicked`: while this device holds nothing for a key,
/// `asProfilePayload()` omits it, so no branch of `applyFromProfile` can push it and none ever sends a null. The global
/// `PATCH /settings/profile` overwrites per key and stores a null as a value every client reads back, so a `.null` for an
/// unset target, or a default `false` for `translateAuto`, would erase the web's pick. A server value of the key's own type is
/// adopted by the pre-pass in every branch, and a server null un-picks. A server value of the WRONG type reads as the key's
/// default, exactly like a null (the rule the deployed web already follows): never "no change", which would
/// keep a local value the web no longer shows.
@MainActor
final class SettingsSyncTranslationKeysTests: XCTestCase {
    private func isolatedDefaults() throws -> UserDefaults {
        let suite = "SettingsSyncTranslationKeysTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defaults.removePersistentDomain(forName: suite)
        addTeardownBlock { defaults.removePersistentDomain(forName: suite) }
        return defaults
    }

    private func reconcile(_ settings: SettingsManager, _ server: [String: AnyCodableValue]?, _ profile: String) -> [String: AnyCodableValue] {
        settings.applyFromProfileConfirmingPush(server.map { ProProfileSettings(profileName: profile, payload: $0, updatedAt: nil) }, profileName: profile)
    }

    // MARK: - Storage and payload

    /// An unpicked key is absent from the payload. The control: a pick of the DEFAULT is still a pick, so it goes out.
    func test_onAFreshInstall_theTargetIsUnset_andAlwaysTranslateIsOff_andNeitherIsInThePayload() throws {
        let settings = SettingsManager(defaults: try isolatedDefaults())
        XCTAssertNil(settings.translateTargetLanguageRaw)
        XCTAssertFalse(settings.translateAuto)
        XCTAssertNil(settings.asProfilePayload()["translateTargetLanguage"], "unpicked: absent, never a null")
        XCTAssertNil(settings.asProfilePayload()["translateAuto"], "unpicked: absent, never a default false")
        XCTAssertFalse(settings.asProfilePayload().values.contains(.null))

        settings.translateAuto = false
        settings.translateTargetLanguageRaw = "de"
        XCTAssertEqual(settings.asProfilePayload()["translateTargetLanguage"], .string("de"))
        XCTAssertEqual(settings.asProfilePayload()["translateAuto"], .bool(false), "a pick of the default is still a pick")
    }

    func test_theKeys_persistUnderTheirWireNames_andNilRemovesTheTarget() throws {
        let defaults = try isolatedDefaults()
        let settings = SettingsManager(defaults: defaults)
        settings.translateTargetLanguageRaw = "nl"
        settings.translateAuto = true
        XCTAssertEqual(defaults.string(forKey: "translateTargetLanguage"), "nl")
        XCTAssertEqual(defaults.object(forKey: "translateAuto") as? Bool, true)
        XCTAssertEqual(SettingsManager(defaults: defaults).translateTargetLanguageRaw, "nl")
        XCTAssertTrue(SettingsManager(defaults: defaults).translateAuto)
        settings.translateTargetLanguageRaw = nil
        XCTAssertNil(defaults.object(forKey: "translateTargetLanguage"))
    }

    // MARK: - Applying the server's value

    /// A string is a pick whatever it holds (an unknown tag is stored raw, the reader falls back); a null or any other type reads
    /// as unset, so the previous pick is dropped, not kept.
    func test_applyServerValues_adoptsAnyString_andReadsNullOrAnyOtherTypeAsUnset() throws {
        let cases: [(AnyCodableValue, String?)] = [
            (.string("de"), "de"), (.string("ja"), "ja"), (.string("de-DE"), "de-DE"), (.string("not-a-tag"), "not-a-tag"),
            (.null, nil), (.int(3), nil), (.double(1.5), nil), (.bool(true), nil),
            (.array([.string("de")]), nil), (.object(["tag": .string("de")]), nil),
        ]
        for (value, expected) in cases {
            let defaults = try isolatedDefaults()
            let settings = SettingsManager(defaults: defaults)
            settings.translateTargetLanguageRaw = "it"
            _ = reconcile(settings, ["translateTargetLanguage": value], "p-\(UUID().uuidString)")
            XCTAssertEqual(settings.translateTargetLanguageRaw, expected, "\(value)")
            if expected == nil {
                XCTAssertNil(defaults.object(forKey: "translateTargetLanguage"), "a null or wrong-type value un-picks: the stored value is removed (\(value))")
                XCTAssertNil(settings.asProfilePayload()["translateTargetLanguage"], "and the key leaves the payload (\(value))")
            }
        }
    }

    func test_translateAuto_adoptsOnlyABool() throws {
        let cases: [(AnyCodableValue, Bool)] = [(.bool(true), true), (.string("true"), false), (.null, false), (.int(1), false)]
        for (value, expected) in cases {
            let settings = SettingsManager(defaults: try isolatedDefaults())
            _ = reconcile(settings, ["translateAuto": value], "p-\(UUID().uuidString)")
            XCTAssertEqual(settings.translateAuto, expected, "\(value)")
        }
    }

    /// A picked `translateAuto` takes a Bool; a null or any other type reads as the default (off), so the previous pick is dropped
    /// and the stored value is removed, not kept.
    func test_translateAuto_whenPicked_takesABool_andReadsNullOrAnyOtherTypeAsOff() throws {
        let cases: [(AnyCodableValue, picked: Bool, expected: Bool)] = [
            (.bool(false), picked: true, expected: false), (.bool(true), picked: false, expected: true),
            (.string("false"), picked: true, expected: false), (.string("true"), picked: true, expected: false),
            (.int(0), picked: true, expected: false), (.int(1), picked: true, expected: false),
            (.double(1.0), picked: true, expected: false), (.array([.bool(true)]), picked: true, expected: false),
            (.object(["on": .bool(true)]), picked: true, expected: false),
            (.null, picked: true, expected: false),
        ]
        for (value, picked, expected) in cases {
            let defaults = try isolatedDefaults()
            let settings = SettingsManager(defaults: defaults)
            settings.translateAuto = picked
            _ = reconcile(settings, ["translateAuto": value], "p-\(UUID().uuidString)")
            XCTAssertEqual(settings.translateAuto, expected, "picked \(picked) <- \(value)")
            if case .bool = value { continue }
            XCTAssertNil(defaults.object(forKey: "translateAuto"), "a null or wrong-type value un-picks: the stored value is removed (\(value))")
            XCTAssertNil(settings.asProfilePayload()["translateAuto"], "and the key leaves the payload (\(value))")
        }
    }

    // MARK: - A wrong-type server value reads as the default and is never written back

    /// One row per synced key: its wire key, the wrong-typed values the server might hold, the picks a listener can make locally
    /// (each with the value it goes out as), a valid server value, and how to read the key through the settings object.
    private struct WrongTypeRow {
        let key: String
        let wrongValues: [AnyCodableValue]
        let picks: [Pick]
        let validServer: AnyCodableValue
        let read: (SettingsManager) -> AnyCodableValue?
        var pick: (SettingsManager) -> Void { picks[0].apply }
        var pickedWire: AnyCodableValue { picks[0].wire }
    }

    private struct Pick {
        let apply: (SettingsManager) -> Void
        let wire: AnyCodableValue
    }

    private static let strategies: [SyncStrategy] = [.ask, .serverWins, .deviceWins]

    private static let wrongTypeRows: [WrongTypeRow] = [
        WrongTypeRow(
            key: "translateAuto",
            wrongValues: [.int(0), .int(1), .double(1.0), .string("true"), .string("false"), .array([.bool(true)]), .object(["on": .bool(true)])],
            picks: [Pick(apply: { $0.translateAuto = false }, wire: .bool(false)), Pick(apply: { $0.translateAuto = true }, wire: .bool(true))],
            validServer: .bool(true),
            read: { .bool($0.translateAuto) }),
        WrongTypeRow(
            key: "translateTargetLanguage",
            wrongValues: [.bool(true), .int(3), .double(1.5), .array([.string("de")]), .object(["tag": .string("de")])],
            picks: [Pick(apply: { $0.translateTargetLanguageRaw = "nl" }, wire: .string("nl")),
                    Pick(apply: { $0.translateTargetLanguageRaw = "de" }, wire: .string("de"))],
            validServer: .string("fr"),
            read: { settings in settings.translateTargetLanguageRaw.map { AnyCodableValue.string($0) } }),
    ]

    /// What each key reads as when the server's value is unreadable: the key's default.
    private func assertReadsDefault(_ settings: SettingsManager, _ defaults: UserDefaults, _ row: WrongTypeRow, _ message: String) {
        XCTAssertNil(defaults.object(forKey: row.key), "un-picked: \(message)")
        XCTAssertNil(settings.asProfilePayload()[row.key], "and out of the payload: \(message)")
        switch row.key {
        case "translateAuto": XCTAssertFalse(settings.translateAuto, message)
        default: XCTAssertNil(settings.translateTargetLanguageRaw, message)
        }
    }

    /// The core contract, steady state: a listener who had picked the key syncs, then the server holds a wrong-type value. The
    /// key reads its default, the other key is untouched, and this sync and every later one pushes neither a value nor a null for
    /// it, so the server's row is left alone.
    func test_wrongTypeFromTheServer_afterAPick_readsTheDefault_andNeitherAValueNorANullIsEverPushed() throws {
        for row in Self.wrongTypeRows {
            for wrong in row.wrongValues {
                let defaults = try isolatedDefaults()
                let settings = SettingsManager(defaults: defaults)
                settings.translateAuto = true
                settings.translateTargetLanguageRaw = "it"
                let profile = "wrong-\(UUID().uuidString)"
                var server = settings.asProfilePayload()
                _ = reconcile(settings, server, profile)               // fresh adopt: the picks are in the base
                _ = reconcile(settings, server, profile)               // steady state, converged
                server[row.key] = wrong
                let tag = "\(row.key) <- \(wrong)"
                for cycle in 1...3 {
                    let push = reconcile(settings, server, profile)
                    assertReadsDefault(settings, defaults, row, "cycle \(cycle), \(tag)")
                    XCTAssertNil(push[row.key], "no value for the key, cycle \(cycle), \(tag)")
                    XCTAssertFalse(push.values.contains(.null), "and no null, cycle \(cycle), \(tag)")
                }
                if row.key == "translateAuto" {
                    XCTAssertEqual(settings.translateTargetLanguageRaw, "it", "the other key is untouched, \(tag)")
                } else {
                    XCTAssertTrue(settings.translateAuto, "the other key is untouched, \(tag)")
                }
            }
        }
    }

    /// The same contract on the first reconcile for a profile (no base yet, a server view): the fresh-adopt branch.
    func test_wrongTypeFromTheServer_onTheFirstReconcile_readsTheDefault_andNeitherAValueNorANullIsEverPushed() throws {
        for row in Self.wrongTypeRows {
            for wrong in row.wrongValues {
                let defaults = try isolatedDefaults()
                let settings = SettingsManager(defaults: defaults)
                settings.translateAuto = true
                settings.translateTargetLanguageRaw = "it"
                let profile = "wrong-first-\(UUID().uuidString)"
                var server = settings.asProfilePayload()
                server[row.key] = wrong
                let tag = "\(row.key) <- \(wrong)"
                for cycle in 1...3 {
                    let push = reconcile(settings, server, profile)
                    assertReadsDefault(settings, defaults, row, "cycle \(cycle), \(tag)")
                    XCTAssertNil(push[row.key], "no value for the key, cycle \(cycle), \(tag)")
                    XCTAssertFalse(push.values.contains(.null), "and no null, cycle \(cycle), \(tag)")
                }
            }
        }
    }

    /// A device that never picked the key stays unpicked: it reads the default and pushes nothing for it (control for the pre-pass).
    func test_wrongTypeFromTheServer_onADeviceThatNeverPicked_staysUnpicked_andPushesNothing() throws {
        for row in Self.wrongTypeRows {
            for wrong in row.wrongValues {
                let defaults = try isolatedDefaults()
                let settings = SettingsManager(defaults: defaults)
                let profile = "wrong-unpicked-\(UUID().uuidString)"
                var server = settings.asProfilePayload()
                _ = reconcile(settings, server, profile)
                server[row.key] = wrong
                for cycle in 1...2 {
                    let push = reconcile(settings, server, profile)
                    assertReadsDefault(settings, defaults, row, "cycle \(cycle), \(row.key) <- \(wrong)")
                    XCTAssertNil(push[row.key])
                    XCTAssertFalse(push.values.contains(.null))
                }
            }
        }
    }

    /// The listener picks the key while the server still holds the wrong-type value: the pick is a real edit and goes out once,
    /// and after the server has it, nothing more is pushed.
    func test_wrongTypeFromTheServer_thenTheListenerPicks_pushesThePick() throws {
        for row in Self.wrongTypeRows {
            for wrong in row.wrongValues {
                let defaults = try isolatedDefaults()
                let settings = SettingsManager(defaults: defaults)
                settings.translateAuto = true
                settings.translateTargetLanguageRaw = "it"
                let profile = "wrong-pick-\(UUID().uuidString)"
                var server = settings.asProfilePayload()
                _ = reconcile(settings, server, profile)
                server[row.key] = wrong
                _ = reconcile(settings, server, profile)               // the wrong type is applied: un-picked
                row.pick(settings)
                let tag = "\(row.key) <- \(wrong)"
                let push = reconcile(settings, server, profile)
                XCTAssertEqual(push[row.key], row.pickedWire, "the pick is pushed, \(tag)")
                XCTAssertEqual(row.read(settings), row.pickedWire, "and kept, \(tag)")
                server[row.key] = row.pickedWire                       // the server took it
                let after = reconcile(settings, server, profile)
                XCTAssertNil(after[row.key], "nothing more once the server has it, \(tag)")
                XCTAssertEqual(row.read(settings), row.pickedWire, tag)
            }
        }
    }

    /// A valid server value arriving after a wrong-type one applies normally and is not pushed back.
    func test_wrongTypeFromTheServer_thenAValidValue_applies() throws {
        for row in Self.wrongTypeRows {
            for wrong in row.wrongValues {
                let defaults = try isolatedDefaults()
                let settings = SettingsManager(defaults: defaults)
                settings.translateAuto = false
                settings.translateTargetLanguageRaw = "it"
                let profile = "wrong-valid-\(UUID().uuidString)"
                var server = settings.asProfilePayload()
                _ = reconcile(settings, server, profile)
                server[row.key] = wrong
                _ = reconcile(settings, server, profile)
                server[row.key] = row.validServer
                let tag = "\(row.key) <- \(wrong), then \(row.validServer)"
                let push = reconcile(settings, server, profile)
                XCTAssertEqual(row.read(settings), row.validServer, "applied, \(tag)")
                XCTAssertNil(push[row.key], "and not pushed back, \(tag)")
                XCTAssertFalse(push.values.contains(.null), tag)
            }
        }
    }

    /// Review round 1, Important 1, sequence (a): a device that never picked, whose server row later holds a wrong-type value
    /// (written by another client after this device's sync). The sync that sees it must move the base to it, so the listener's
    /// toggle afterwards is a local change against an unchanged server row and goes out, under every strategy.
    func test_wrongTypeArrivingWhileUnpicked_thenAPick_isPushed_underEveryStrategy() throws {
        for row in Self.wrongTypeRows {
            for wrong in row.wrongValues {
                for strategy in Self.strategies {
                    for pick in row.picks {
                        let defaults = try isolatedDefaults()
                        let settings = SettingsManager(defaults: defaults)
                        settings.syncConflictStrategy = strategy
                        let profile = "wrong-a-\(UUID().uuidString)"
                        var server = settings.asProfilePayload()           // neither translate key: this device never picked
                        _ = reconcile(settings, server, profile)           // first reconcile: the base has no entry for the key
                        _ = reconcile(settings, server, profile)           // steady state
                        server[row.key] = wrong                            // another client writes the unreadable value
                        let tag = "\(row.key) <- \(wrong), \(strategy), pick \(pick.wire)"
                        for cycle in 1...2 {
                            let push = reconcile(settings, server, profile)
                            assertReadsDefault(settings, defaults, row, "cycle \(cycle), \(tag)")
                            XCTAssertNil(push[row.key], "nothing pushed while unpicked, cycle \(cycle), \(tag)")
                        }
                        pick.apply(settings)
                        let push = reconcile(settings, server, profile)
                        XCTAssertEqual(push[row.key], pick.wire, "the pick is pushed, \(tag)")
                        XCTAssertEqual(row.read(settings), pick.wire, "and kept, \(tag)")
                        XCTAssertFalse(push.values.contains(.null), tag)
                        server[row.key] = pick.wire                        // the server took it
                        let after = reconcile(settings, server, profile)
                        XCTAssertNil(after[row.key], "nothing more once the server has it, \(tag)")
                        XCTAssertEqual(row.read(settings), pick.wire, tag)
                    }
                }
            }
        }
    }

    /// Review round 1, Important 1, sequences (b) and (c): a device that picked, whose server row goes wrong type, and is then
    /// rewritten to a null, a different wrong type, or removed, before the listener picks again. Each rewrite is seen by a sync, so
    /// the base follows it and the pick is pushed, under every strategy.
    func test_wrongTypeThenAnotherUnreadableValue_thenAPick_isPushed_underEveryStrategy() throws {
        for row in Self.wrongTypeRows {
            for (index, wrong) in row.wrongValues.enumerated() {
                let other = row.wrongValues[(index + 1) % row.wrongValues.count]
                let seconds: [AnyCodableValue?] = [.null, other, nil]
                for second in seconds {
                    for strategy in Self.strategies {
                        let defaults = try isolatedDefaults()
                        let settings = SettingsManager(defaults: defaults)
                        settings.translateAuto = true
                        settings.translateTargetLanguageRaw = "it"
                        settings.syncConflictStrategy = strategy
                        let profile = "wrong-b-\(UUID().uuidString)"
                        var server = settings.asProfilePayload()
                        _ = reconcile(settings, server, profile)           // fresh adopt: the picks are in the base
                        _ = reconcile(settings, server, profile)
                        server[row.key] = wrong
                        _ = reconcile(settings, server, profile)           // un-picked, the base takes the wrong value
                        if let second { server[row.key] = second } else { server.removeValue(forKey: row.key) }
                        let tag = "\(row.key) <- \(wrong) then \(second.map { "\($0)" } ?? "absent"), \(strategy)"
                        for cycle in 1...2 {
                            let push = reconcile(settings, server, profile)
                            assertReadsDefault(settings, defaults, row, "cycle \(cycle), \(tag)")
                            XCTAssertNil(push[row.key], "cycle \(cycle), \(tag)")
                            XCTAssertFalse(push.values.contains(.null), "cycle \(cycle), \(tag)")
                        }
                        row.pick(settings)
                        let push = reconcile(settings, server, profile)
                        XCTAssertEqual(push[row.key], row.pickedWire, "the pick is pushed, \(tag)")
                        XCTAssertEqual(row.read(settings), row.pickedWire, "and kept, \(tag)")
                    }
                }
            }
        }
    }

    /// The migration branch (no base to read: the first sync was already done under the old model, or the saved base fails to
    /// decode, which `loadProfileBaseSnapshot` reads as no base). It never applies the server's value over one this device holds, so
    /// a held pick is pushed over a wrong-type row, a pick being a listener's choice; a key this device never picked pushes nothing,
    /// no null either, and stays unpicked. The next reconcile (steady state, with a base now) then follows the server, so a pick
    /// made after it is pushed too.
    func test_migrationBranch_aHeldPickIsPushedOverAWrongType_aNeverPickedKeyPushesNothing_andALaterPickPushes() throws {
        for shape in ["the first sync was done and no base was kept", "the saved base fails to decode"] {
            for row in Self.wrongTypeRows {
                for wrong in row.wrongValues {
                    for picked in [true, false] {
                        let defaults = try isolatedDefaults()
                        let settings = SettingsManager(defaults: defaults)
                        let profile = "wrong-migration-\(UUID().uuidString)"
                        settings.markProFirstSyncCompleted(profileName: profile)
                        if shape.hasSuffix("decode") { defaults.set(Data("not json".utf8), forKey: "proSettingsBase_\(profile)") }
                        if picked { row.pick(settings) }
                        var server = settings.asProfilePayload()
                        server[row.key] = wrong
                        let tag = "[\(shape)] \(row.key) <- \(wrong), picked \(picked)"

                        let push = reconcile(settings, server, profile)
                        XCTAssertFalse(push.values.contains(.null), "no null, \(tag)")
                        if picked {
                            XCTAssertEqual(push[row.key], row.pickedWire, "a held pick is pushed, \(tag)")
                            XCTAssertEqual(row.read(settings), row.pickedWire, "and kept, \(tag)")
                            server[row.key] = row.pickedWire               // the server took it
                            XCTAssertNil(reconcile(settings, server, profile)[row.key], "and not pushed again, \(tag)")
                            XCTAssertEqual(row.read(settings), row.pickedWire, tag)
                        } else {
                            XCTAssertNil(push[row.key], "an unpicked key pushes nothing, \(tag)")
                            assertReadsDefault(settings, defaults, row, tag)
                            XCTAssertNil(reconcile(settings, server, profile)[row.key], "and still nothing on the next sync, \(tag)")
                            row.pick(settings)
                            XCTAssertEqual(reconcile(settings, server, profile)[row.key], row.pickedWire, "a later pick is pushed, \(tag)")
                        }
                    }
                }
            }
        }
    }

    /// The migration branch must record the server's unreadable value for an unpicked key, so a pick made BEFORE the
    /// next sync is pushed (the test above steps around this with a reconcile between the migration sync and the pick).
    func test_migrationBranch_aPickBeforeTheNextSync_isPushed_underEveryStrategy() throws {
        for shape in ["the first sync was done and no base was kept", "the saved base fails to decode"] {
            for strategy in Self.strategies {
                for row in Self.wrongTypeRows {
                    for wrong in row.wrongValues {
                        let defaults = try isolatedDefaults()
                        let settings = SettingsManager(defaults: defaults)
                        settings.syncConflictStrategy = strategy
                        let profile = "wrong-migration-pick-\(UUID().uuidString)"
                        settings.markProFirstSyncCompleted(profileName: profile)
                        if shape.hasSuffix("decode") { defaults.set(Data("not json".utf8), forKey: "proSettingsBase_\(profile)") }
                        var server = settings.asProfilePayload()
                        server[row.key] = wrong
                        let tag = "[\(shape), \(strategy)] \(row.key) <- \(wrong)"

                        let migration = reconcile(settings, server, profile)
                        XCTAssertNil(migration[row.key], "the migration branch pushes nothing for the key, \(tag)")
                        XCTAssertFalse(migration.values.contains(.null), tag)
                        row.pick(settings)                                     // before the next sync
                        let push = reconcile(settings, server, profile)
                        XCTAssertEqual(push[row.key], row.pickedWire, "the pick made before the next sync is pushed, \(tag)")
                        XCTAssertEqual(row.read(settings), row.pickedWire, "and kept, \(tag)")
                    }
                }
            }
        }
    }

    /// A local edit not yet pushed meets the wrong-type value as a genuine conflict, so `syncConflictStrategy` decides (the Hard
    /// Rule: respect it in all code paths): the server's side reads as the default; the device's side pushes its edit.
    func test_wrongTypeFromTheServer_againstAnUnpushedPick_followsTheConflictStrategy() throws {
        let strategies: [(SyncStrategy, devicePushes: Bool)] = [(.serverWins, false), (.ask, false), (.deviceWins, true)]
        for row in Self.wrongTypeRows {
            for (strategy, devicePushes) in strategies {
                let defaults = try isolatedDefaults()
                let settings = SettingsManager(defaults: defaults)
                settings.translateAuto = true
                settings.translateTargetLanguageRaw = "it"
                settings.syncConflictStrategy = strategy
                let profile = "wrong-conflict-\(UUID().uuidString)"
                var server = settings.asProfilePayload()
                _ = reconcile(settings, server, profile)
                row.pick(settings)                                     // an edit the server has not seen
                server[row.key] = row.wrongValues[0]
                let push = reconcile(settings, server, profile)
                let tag = "\(row.key), \(strategy)"
                if devicePushes {
                    XCTAssertEqual(push[row.key], row.pickedWire, tag)
                    XCTAssertEqual(row.read(settings), row.pickedWire, tag)
                } else {
                    XCTAssertNil(push[row.key], tag)
                    assertReadsDefault(settings, defaults, row, tag)
                }
                XCTAssertFalse(push.values.contains(.null), tag)
            }
        }
    }

    // MARK: - What a device pushes

    func test_aFreshDevice_withNoServerView_pushesNoTranslationKey_untilTheListenerPicks() throws {
        let settings = SettingsManager(defaults: try isolatedDefaults())
        let first = reconcile(settings, nil, "fresh-\(UUID().uuidString)")
        XCTAssertNil(first["translateTargetLanguage"])
        XCTAssertNil(first["translateAuto"])
        let picked = SettingsManager(defaults: try isolatedDefaults())
        picked.translateTargetLanguageRaw = "de"
        picked.translateAuto = false
        let push = reconcile(picked, nil, "fresh-\(UUID().uuidString)")
        XCTAssertEqual(push["translateTargetLanguage"], .string("de"))
        XCTAssertEqual(push["translateAuto"], .bool(false), "a picked default goes out: a choice is a choice")
    }

    func test_aFreshDevice_whoseServerHasAPick_adoptsIt_andPushesNoTarget() throws {
        let settings = SettingsManager(defaults: try isolatedDefaults())
        let push = reconcile(settings, ["translateTargetLanguage": .string("nl"), "translateAuto": .bool(true)], "adopt-\(UUID().uuidString)")
        XCTAssertEqual(settings.translateTargetLanguageRaw, "nl")
        XCTAssertTrue(settings.translateAuto)
        XCTAssertNil(push["translateTargetLanguage"])
        XCTAssertNil(push["translateAuto"])
    }

    func test_EDGE_aFreshDevice_whoseServerHasNoTarget_neverSeedsANull() throws {
        let settings = SettingsManager(defaults: try isolatedDefaults())
        let push = reconcile(settings, ["autopilot": .string("off")], "seed-\(UUID().uuidString)")
        XCTAssertNil(push["translateTargetLanguage"])
        XCTAssertNil(push["translateAuto"])
        XCTAssertFalse(push.values.contains(.null))
    }

    /// Review Focus 3: the steady-state merge, not only the fresh adopt, must never write the unset target.
    func test_steadyState_anUnsetTarget_isNeverPushed() throws {
        let settings = SettingsManager(defaults: try isolatedDefaults())
        let profile = "steady-\(UUID().uuidString)"
        _ = reconcile(settings, ["autopilot": .string("off")], profile)          // establishes the base
        let push = reconcile(settings, ["autopilot": .string("off")], profile)   // the server still has no target
        XCTAssertNil(push["translateTargetLanguage"])
        XCTAssertNil(push["translateAuto"])
        XCTAssertNil(settings.translateTargetLanguageRaw)
    }

    /// The web's one-time prompt wrote the target while this device had none. It is a pick: adopted, read through
    /// `TranslationLanguage.target`, never rewritten or pushed back.
    func test_EDGE_aStoredRegionTag_fromAnotherWriter_isAPick_andIsNeverRewritten() throws {
        let settings = SettingsManager(defaults: try isolatedDefaults())
        let profile = "web-\(UUID().uuidString)"
        _ = reconcile(settings, ["autopilot": .string("off")], profile)
        let push = reconcile(settings, ["autopilot": .string("off"), "translateTargetLanguage": .string("de-DE")], profile)
        XCTAssertEqual(settings.translateTargetLanguageRaw, "de-DE")
        XCTAssertEqual(TranslationLanguage.target(chosen: settings.translateTargetLanguageRaw, preferred: ["en"]), "de")
        XCTAssertNil(push["translateTargetLanguage"])
    }

    func test_Scenario_upgrade_aBaseWithoutTheKeys_adoptsTheWebsPick_andPushesNeither() throws {
        let defaults = try isolatedDefaults()
        let settings = SettingsManager(defaults: defaults)
        let profile = "upgrade-\(UUID().uuidString)"
        var server = settings.asProfilePayload()
        server.removeValue(forKey: "translateTargetLanguage")
        server.removeValue(forKey: "translateAuto")
        _ = reconcile(settings, server, profile)                       // the device as 26.10 left it
        let baseKey = "proSettingsBase_\(profile)"
        var base = try JSONDecoder().decode([String: AnyCodableValue].self, from: try XCTUnwrap(defaults.data(forKey: baseKey)))
        base.removeValue(forKey: "translateTargetLanguage")
        base.removeValue(forKey: "translateAuto")
        defaults.set(try JSONEncoder().encode(base), forKey: baseKey)
        server["translateTargetLanguage"] = .string("fr")
        server["translateAuto"] = .bool(true)
        let push = reconcile(settings, server, profile)
        XCTAssertEqual(settings.translateTargetLanguageRaw, "fr")
        XCTAssertTrue(settings.translateAuto)
        XCTAssertNil(push["translateTargetLanguage"])
        XCTAssertNil(push["translateAuto"])
    }

    /// The legacy-migration branch (`base == nil`, first sync already done) pushes every local key that differs from the
    /// server. A `.null` target or a default `translateAuto: false` held locally would be PATCHed over the web's picks. Unpicked, the
    /// device holds neither: the pre-pass adopts the web's values and the push carries nothing of the two, and no null.
    func test_migrationBranch_aNeverPickedDevice_adoptsTheWebsPicks_andPushesNeither() throws {
        let settings = SettingsManager(defaults: try isolatedDefaults())
        let profile = "migration-\(UUID().uuidString)"
        settings.markProFirstSyncCompleted(profileName: profile)
        let push = reconcile(settings, ["translateTargetLanguage": .string("nl"), "translateAuto": .bool(true)], profile)
        XCTAssertEqual(settings.translateTargetLanguageRaw, "nl")
        XCTAssertTrue(settings.translateAuto)
        XCTAssertNil(push["translateTargetLanguage"])
        XCTAssertNil(push["translateAuto"])
        XCTAssertFalse(push.values.contains(.null), "a null would be stored on the server and read back by every client")
    }
}

/// "Finished Episodes in Playlists", a setting the listener can change, Play Again (`false`, the default) or Skip (`true`), stored as `playlistSkipFinished` and
/// synced as a global Pro setting under the one wire key `SettingsManager.playlistSkipFinishedWireKey`.
///
/// The server's rule: absent or `false` is Play Again; a value that is not a JSON
/// bool is held verbatim and read as Play Again, never rewritten, never nulled. This build has no hold for a global Bool (the
/// verbatim hold, `heldEnumWireKeys`, is for the five enum strings), so the key is a row of `omittedUntilPicked`: absent from the
/// payload until the listener picks it here (or a bool arrives), a non-bool reads as Play Again and un-picks it, and nothing is
/// pushed until the listener changes it here. The server keeps its value verbatim meanwhile.
@MainActor
final class PlaylistSkipFinishedSettingTests: XCTestCase {
    private static let key = "playlistSkipFinished"
    private static let strategies: [SyncStrategy] = [.ask, .serverWins, .deviceWins]
    /// The three shapes of `applyFromProfile`: no base and no first sync, no base after a first sync, and a base.
    private enum Branch: CaseIterable { case freshAdopt, migration, steadyState }

    private func isolatedDefaults() throws -> UserDefaults {
        let suite = "PlaylistSkipFinishedSettingTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defaults.removePersistentDomain(forName: suite)
        addTeardownBlock { defaults.removePersistentDomain(forName: suite) }
        return defaults
    }

    private func reconcile(_ settings: SettingsManager, _ server: [String: AnyCodableValue]?, _ profile: String) -> [String: AnyCodableValue] {
        settings.applyFromProfileConfirmingPush(server.map { ProProfileSettings(profileName: profile, payload: $0, updatedAt: nil) },
                                                profileName: profile)
    }

    /// A manager in `branch` for a fresh profile name: the steady state has synced once with a server that lacked the key.
    private func manager(in branch: Branch, profile: String) throws -> SettingsManager {
        let settings = SettingsManager(defaults: try isolatedDefaults())
        switch branch {
        case .freshAdopt: break
        case .migration: settings.markProFirstSyncCompleted(profileName: profile)
        case .steadyState: _ = reconcile(settings, ["volumeBoost": .bool(false)], profile)
        }
        return settings
    }

    func test_theWireKey_isOneConstant() {
        XCTAssertEqual(SettingsManager.playlistSkipFinishedWireKey, Self.key)
    }

    func test_byDefault_itIsPlayAgain_unpicked_andAbsentFromThePayload() throws {
        let defaults = try isolatedDefaults()
        let settings = SettingsManager(defaults: defaults)
        XCTAssertFalse(settings.playlistSkipFinished, "Play Again by default")
        XCTAssertNil(defaults.object(forKey: Self.key))
        XCTAssertNil(settings.asProfilePayload()[Self.key], "unpicked: absent, never a default false and never a null")
    }

    func test_aPick_persistsUnderTheWireKey_andGoesOutAsItself() throws {
        let defaults = try isolatedDefaults()
        let settings = SettingsManager(defaults: defaults)
        settings.playlistSkipFinished = true
        XCTAssertEqual(defaults.object(forKey: Self.key) as? Bool, true)
        XCTAssertTrue(SettingsManager(defaults: defaults).playlistSkipFinished)
        XCTAssertEqual(settings.asProfilePayload()[Self.key], .bool(true))
        settings.playlistSkipFinished = false
        XCTAssertEqual(settings.asProfilePayload()[Self.key], .bool(false), "picking Play Again is still a pick")
    }

    func test_thePull_appliesABool_inEveryBranch() throws {
        for branch in Branch.allCases {
            for value in [true, false] {
                let profile = "pull_\(UUID().uuidString)"
                let settings = try manager(in: branch, profile: profile)
                settings.playlistSkipFinished = !value
                if branch == .steadyState { _ = reconcile(settings, [Self.key: .bool(!value)], profile) }

                let push = reconcile(settings, [Self.key: .bool(value)], profile)

                if branch == .migration {
                    // The legacy migration never adopts over a value this device holds (`applyFromProfile`); a pick here wins.
                    XCTAssertEqual(push[Self.key], .bool(!value), "[\(branch)] the pick is re-asserted")
                } else {
                    XCTAssertEqual(settings.playlistSkipFinished, value, "[\(branch)] \(value) is applied")
                    XCTAssertNil(push[Self.key], "[\(branch)] and not pushed back")
                }
            }
            // An unpicked device adopts the server's bool in every branch.
            let profile = "pullUnpicked_\(UUID().uuidString)"
            let settings = try manager(in: branch, profile: profile)
            let push = reconcile(settings, [Self.key: .bool(true)], profile)
            XCTAssertTrue(settings.playlistSkipFinished, "[\(branch)] an unpicked device adopts Skip")
            XCTAssertNil(push[Self.key], "[\(branch)] and pushes nothing")
        }
    }

    func test_thePush_carriesTheListenersPick_whenTheServerLacksTheKey() throws {
        for branch in Branch.allCases {
            let profile = "push_\(UUID().uuidString)"
            let settings = try manager(in: branch, profile: profile)
            settings.playlistSkipFinished = true

            let push = reconcile(settings, ["volumeBoost": .bool(false)], profile)

            XCTAssertEqual(push[Self.key], .bool(true), "[\(branch)] the listener's Skip goes out")
        }
    }

    func test_absentOnThePull_leavesTheLocalValueAlone() throws {
        for branch in Branch.allCases {
            let profile = "absent_\(UUID().uuidString)"
            let settings = try manager(in: branch, profile: profile)
            settings.playlistSkipFinished = true
            for cycle in 1...2 {
                _ = reconcile(settings, ["volumeBoost": .bool(false)], profile)
                XCTAssertTrue(settings.playlistSkipFinished, "[\(branch)] cycle \(cycle): an absent key changes nothing")
            }
        }
    }

    /// The server's rule for a value that is not a JSON bool: read as Play Again, never rewritten, never nulled. Across three
    /// cycles, for a device that never picked and for one that picked Skip and agreed it with the server first.
    func test_aValueThatIsNotABool_readsAsPlayAgain_andNothingIsEverPushed() throws {
        let values: [AnyCodableValue] = [.string("skip"), .string("true"), .int(1), .double(1), .null, .array([.bool(true)]),
                                         .object(["v": .bool(true)])]
        for branch in Branch.allCases {
            for picked in [false, true] {
                for value in values {
                    let label = "[\(branch), \(picked ? "picked Skip" : "unpicked")] \(value)"
                    let profile = "nonBool_\(UUID().uuidString)"
                    let settings = try manager(in: branch, profile: profile)
                    if picked {
                        settings.playlistSkipFinished = true
                        if branch == .steadyState { _ = reconcile(settings, [Self.key: .bool(true)], profile) }
                    }
                    for cycle in 1...3 {
                        let push = reconcile(settings, [Self.key: value], profile)
                        XCTAssertFalse(settings.playlistSkipFinished, "\(label) cycle \(cycle): reads as Play Again")
                        XCTAssertNil(push[Self.key], "\(label) cycle \(cycle): the server's value is never rewritten or nulled")
                    }
                }
            }
        }
    }

    /// The legacy-migration branch (no base, a first sync done) with a stored value meets a
    /// non-bool server value. The value may be one this device adopted from another profile's server (it is stored whenever a
    /// bool arrives), or one the listener picked here before the migration. Either way a non-bool server value un-picks the key, in
    /// this branch as in every other: it reads as Play Again and nothing is pushed over the server's value.
    func test_migrationBranch_aStoredValue_meetingANonBoolServerValue_isUnpicked_andNothingIsPushed() throws {
        for origin in ["adopted from another profile's server", "picked here"] {
            for value in [AnyCodableValue.string("skip"), .int(1), .null] {
                let defaults = try isolatedDefaults()
                let settings = SettingsManager(defaults: defaults)
                if origin == "picked here" {
                    settings.playlistSkipFinished = true
                } else {
                    _ = reconcile(settings, [Self.key: .bool(true)], "other_\(UUID().uuidString)")
                }
                XCTAssertTrue(settings.playlistSkipFinished, "precondition [\(origin)]: Skip is stored")
                let profile = "migration_\(UUID().uuidString)"
                settings.markProFirstSyncCompleted(profileName: profile)

                let push = reconcile(settings, [Self.key: value], profile)

                XCTAssertNil(push[Self.key], "[\(origin), \(value)] the stored value is not re-asserted over the server's value")
                XCTAssertFalse(settings.playlistSkipFinished, "[\(origin), \(value)] it reads as Play Again")
                XCTAssertNil(defaults.object(forKey: Self.key), "[\(origin), \(value)] and the key is un-picked")
            }
        }
    }

    /// "Push only after the listener changes the setting here": once the listener picks, the pick goes out over the server's
    /// non-bool, under every strategy.
    func test_aPickMadeHere_afterANonBoolServerValue_isPushed_underEveryStrategy() throws {
        for strategy in Self.strategies {
            let profile = "pickAfter_\(strategy)_\(UUID().uuidString)"
            let settings = try manager(in: .steadyState, profile: profile)
            settings.syncConflictStrategy = strategy
            _ = reconcile(settings, [Self.key: .string("skip")], profile)
            XCTAssertFalse(settings.playlistSkipFinished, "precondition [\(strategy)]")

            settings.playlistSkipFinished = true
            let push = reconcile(settings, [Self.key: .string("skip")], profile)

            XCTAssertEqual(push[Self.key], .bool(true), "[\(strategy)] the listener's change here goes out")
            XCTAssertTrue(settings.playlistSkipFinished, "[\(strategy)] and stays")
        }
    }
}
