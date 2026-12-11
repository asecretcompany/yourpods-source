import XCTest
@testable import YourPods

/// The layout keys travel as a JSON-encoded **string**, never as a JSON array.
///
/// `AnyCodableValue` on every build up to and including 26.8 throws on an array,
/// and that failure is not scoped to the offending key: it fails the entire
/// `GET /settings/profile` decode, which `ProSyncOrchestrator` catches and
/// treats as "no server view". So one array under `homeSections` silently stops
/// a 26.8 device receiving *any* synced setting, while it carries on pushing its
/// own — indistinguishable on screen from having no connection.
///
/// 26.9 shipped an unconditional array writer, so this is cleanup of a live
/// condition rather than prevention of a future one: a tester running 26.9 on
/// one device and 26.8 on another has dead settings sync on the 26.8 device now.
///
/// Encoding the document as a string keeps the payload all-scalar, so an older
/// build stores an opaque value it does not understand and everything else keeps
/// working. That is the requirement in the maintainer's words — "sync works even if it's
/// from an old version, folks might not update all at once" — and it is why this
/// is a hard invariant rather than a preference.
final class LayoutWireEncodingTests: XCTestCase {

    // MARK: - The 26.8 safety invariant

    func test_layoutValue_encodesAsAString_notAnArray() {
        let value = SettingsManager.layoutValue(LayoutCatalog.homeSections)

        guard case .string = value else {
            return XCTFail("Layout must go on the wire as a string; an array poisons every build <= 26.8")
        }
    }

    /// The invariant that actually protects users, asserted where it ships.
    ///
    /// The check above can be satisfied by a helper nothing calls. This one walks
    /// the real payload that `ProSyncOrchestrator` PATCHes, so a future key that
    /// reintroduces an array is caught even if it never goes through
    /// `layoutValue`.
    func test_asProfilePayload_containsNoArrayOrObjectValues() {
        let payload = SettingsManager(defaults: Self.isolatedDefaults()).asProfilePayload()

        for (key, value) in payload {
            switch value {
            case .array:
                XCTFail("'\(key)' is an array — a 26.8 device cannot decode the payload at all")
            case .object:
                XCTFail("'\(key)' is an object — same decode failure as an array on <= 26.8")
            default:
                continue
            }
        }
        XCTAssertNotNil(payload["homeSections"], "Precondition: the layout keys should be in the payload")
        XCTAssertNotNil(payload["navItems"])
    }

    // MARK: - Determinism

    /// Encoding must be byte-identical across encodes, including for entries this
    /// build cannot model.
    ///
    /// A foreign entry is stored as an `AnyCodableValue.object`, i.e. a Swift
    /// `Dictionary`, whose iteration order is randomized *per process*. Without
    /// `.sortedKeys` the same document serializes to different bytes on each
    /// launch, so the key reads dirty against its own base snapshot forever —
    /// one PATCH per launch, indefinitely, with nothing on screen.
    func test_layoutValue_isByteIdenticalAcrossEncodes_evenWithAForeignEntry() {
        let foreign = AnyCodableValue.object([
            "zeta": .string("z"),
            "alpha": .int(1),
            "middle": .bool(true),
            "beta": .double(2.5),
            "nested": .object(["b": .string("2"), "a": .string("1")])
        ])
        let layout = [
            LayoutItem("recentlyUpdated", visible: true),
            LayoutItem(foreign: foreign),
            LayoutItem("filter", visible: false, param: "unplayed")
        ]

        guard case .string(let first) = SettingsManager.layoutValue(layout),
              case .string(let second) = SettingsManager.layoutValue(layout) else {
            return XCTFail("Layout must encode as a string")
        }

        XCTAssertEqual(first, second, "Same document must serialize to identical bytes")
        XCTAssertTrue(first.contains("\"alpha\""), "Sanity: the foreign entry should survive into the JSON")
    }

    /// `param` is emitted even when empty.
    ///
    /// The spec made `param` non-optional so both clients could diff these
    /// arrays structurally. Under a string encoding an omitted key would also
    /// make two representations of the same document unequal as bytes, so this
    /// pins the field against a future `String?` + `encodeIfPresent` refactor.
    func test_layoutValue_alwaysEmitsParam_evenWhenEmpty() {
        guard case .string(let json) = SettingsManager.layoutValue([LayoutItem("nowPlaying", visible: true)]) else {
            return XCTFail("Layout must encode as a string")
        }

        XCTAssertTrue(json.contains("\"param\""),
                      "param must be present even when empty, or two encodings of one document differ as bytes")
    }

    // MARK: - Reading

    func test_layout_roundTripsThroughTheStringEncoding() {
        let original = [
            LayoutItem("recentlyUpdated", visible: true),
            LayoutItem("filter", visible: false, param: "unplayed"),
            LayoutItem("group", visible: true, param: "6E7C-UUID")
        ]

        let decoded = SettingsManager.layout(from: SettingsManager.layoutValue(original))

        XCTAssertEqual(decoded, original)
    }

    func test_layout_roundTripsAForeignEntryVerbatim() {
        let foreign = AnyCodableValue.object(["type": .int(7), "visible": .string("yes")])
        let original = [LayoutItem("nowPlaying", visible: true), LayoutItem(foreign: foreign)]

        let decoded = SettingsManager.layout(from: SettingsManager.layoutValue(original))

        XCTAssertEqual(decoded, original, "An entry this build cannot model must survive the string encoding intact")
    }

    /// A layout written by 26.9's array writer must still be readable.
    ///
    /// Load-bearing in two directions: those arrays are already in real payloads
    /// (26.9 has been on TestFlight writing them), and if the string writer ever
    /// has to be reverted, this is what stops already-written values reading as
    /// corruption.
    func test_layout_stillDecodesTheLegacyArrayEncoding() {
        let legacy = AnyCodableValue.array([
            .object(["type": .string("recentlyUpdated"), "visible": .bool(true), "param": .string("")]),
            .object(["type": .string("filter"), "visible": .bool(false), "param": .string("unplayed")])
        ])

        XCTAssertEqual(SettingsManager.layout(from: legacy),
                       [LayoutItem("recentlyUpdated", visible: true),
                        LayoutItem("filter", visible: false, param: "unplayed")],
                       "26.9 wrote arrays; they must keep decoding or those layouts read as corruption")
    }

    /// EDGE: a string that is not a layout document is left alone, not adopted.
    ///
    /// The apply site is `if let layout = layout(from:) { ... }`, so returning
    /// nil means "leave the stored layout untouched" — which is what must happen
    /// for a value belonging to some other client.
    func test_layout_returnsNil_forAStringThatIsNotALayout() {
        XCTAssertNil(SettingsManager.layout(from: .string("MyObsidianVault")))
        XCTAssertNil(SettingsManager.layout(from: .string("[1, 2, 3]")))
        XCTAssertNil(SettingsManager.layout(from: .string("")))
        XCTAssertNil(SettingsManager.layout(from: .int(3)))
    }

    // MARK: - Parse before compare

    /// Two byte-different encodings of the same document must compare equal.
    ///
    /// This is the rule that keeps the key from being permanently dirty. Web
    /// serializes independently, so its bytes will differ from ours — key order,
    /// spacing, number formatting — while describing an identical layout. A byte
    /// comparison there yields a PATCH on every single sync cycle, forever, with
    /// no user-visible symptom and no error.
    ///
    /// Deliberately narrow: only the two registered document keys are parsed.
    /// Free-text settings can legitimately begin with `[`, and sniffing every
    /// string would let a vault name be reinterpreted as a layout.
    func test_settingValuesEqual_forALayoutKey_comparesParsedNotBytes() {
        let ours = SettingsManager.layoutValue([
            LayoutItem("recentlyUpdated", visible: true),
            LayoutItem("filter", visible: false, param: "unplayed")
        ])
        // The same document as another client might serialize it: different key
        // order, whitespace, and `true` spelled the same but positioned later.
        let theirs = AnyCodableValue.string(
            """
            [ {"visible": true, "param": "", "type": "recentlyUpdated"},
              {"param": "unplayed", "type": "filter", "visible": false} ]
            """
        )

        XCTAssertNotEqual(ours, theirs, "Precondition: these must differ as raw values, or the test proves nothing")
        XCTAssertTrue(SettingsManager.settingValuesEqual(ours, theirs, forKey: "homeSections"),
                      "Same document, different bytes — must compare equal or the key is dirty on every cycle")
    }

    func test_settingValuesEqual_forALayoutKey_stillSeesAGenuineDifference() {
        let a = SettingsManager.layoutValue([LayoutItem("recentlyUpdated", visible: true)])
        let b = SettingsManager.layoutValue([LayoutItem("recentlyUpdated", visible: false)])

        XCTAssertFalse(SettingsManager.settingValuesEqual(a, b, forKey: "homeSections"),
                       "A real change must still read as changed")
    }

    /// Order is significant: these arrays *are* the display order.
    func test_settingValuesEqual_forALayoutKey_treatsReorderingAsAChange() {
        let a = SettingsManager.layoutValue([LayoutItem("nowPlaying", visible: true),
                                             LayoutItem("quickActions", visible: true)])
        let b = SettingsManager.layoutValue([LayoutItem("quickActions", visible: true),
                                             LayoutItem("nowPlaying", visible: true)])

        XCTAssertFalse(SettingsManager.settingValuesEqual(a, b, forKey: "homeSections"),
                       "Reordering is the whole point of the feature — it must read as a change")
    }

    /// A non-layout key is never parsed, even when its value looks like JSON.
    func test_settingValuesEqual_forANonLayoutKey_comparesRaw() {
        let a = AnyCodableValue.string("[{\"type\":\"a\",\"visible\":true,\"param\":\"\"}]")
        let b = AnyCodableValue.string("[ {\"visible\":true,\"param\":\"\",\"type\":\"a\"} ]")

        XCTAssertFalse(SettingsManager.settingValuesEqual(a, b, forKey: "obsidianVaultName"),
                       "Free text must never be sniffed as a layout — a vault name is not a document")
    }

    /// An unparseable value falls back to byte equality rather than reading as
    /// equal-to-everything, which would make the key permanently clean and
    /// silently stop syncing it.
    func test_settingValuesEqual_forALayoutKey_fallsBackToByteEqualityWhenUnparseable() {
        XCTAssertTrue(SettingsManager.settingValuesEqual(.string("nonsense"), .string("nonsense"),
                                                         forKey: "homeSections"))
        XCTAssertFalse(SettingsManager.settingValuesEqual(.string("nonsense"), .string("other"),
                                                          forKey: "homeSections"))
    }

    // MARK: - Parsed-document equality with a foreign entry

    /// The settings sync contract's rule is that the equality
    /// basis must be the parsed document itself, never a re-encoded fingerprint
    /// of it. The parse-before-compare tests above only ever compare *modelled*
    /// entries, whose three fields both clients normalize. A foreign entry's
    /// sub-object is the one part nobody normalizes, so it is where a
    /// fingerprint basis and a parsed basis could diverge — rarest case, and
    /// until now the untested one.
    func test_settingValuesEqual_forALayoutKey_comparesParsed_evenWithAForeignEntry() {
        let ours = SettingsManager.layoutValue([
            LayoutItem("recentlyUpdated", visible: true),
            LayoutItem(wire: .object([
                "kind": .string("futureSection"),
                "payload": .object(["deep": .array([.int(1), .int(2)]), "on": .bool(true)])
            ]))
        ])
        // The same document as the server hands it back: jsonb canonicalises on
        // storage (a space after each colon, its own key order), and nothing
        // normalizes the inside of the foreign entry.
        let theirs = AnyCodableValue.string(
            "[{\"param\": \"\", \"type\": \"recentlyUpdated\", \"visible\": true}, "
            + "{\"payload\": {\"on\": true, \"deep\": [1, 2]}, \"kind\": \"futureSection\"}]"
        )

        XCTAssertNotEqual(ours, theirs, "Precondition: these must differ as raw values, or the test proves nothing")
        XCTAssertTrue(SettingsManager.settingValuesEqual(ours, theirs, forKey: "homeSections"),
                      "Same document, foreign entry rendered by another serializer — must compare equal")
    }

    /// Characterizes the fingerprint behind `LayoutItem.id`, because the near
    /// miss that produced the contract rule turned on whether it is
    /// order-sensitive. It is not: it re-encodes the already-parsed value with
    /// `.sortedKeys`, which normalizes exactly what a foreign sub-object's key
    /// order varies.
    func test_foreignEntryIdentity_isIndependentOfIncomingKeyOrder() {
        let a = LayoutItem(wire: .object(["kind": .string("x"),
                                          "payload": .object(["b": .int(2), "a": .int(1)])]))
        let b = LayoutItem(wire: .object(["payload": .object(["a": .int(1), "b": .int(2)]),
                                          "kind": .string("x")]))

        XCTAssertTrue(a.isForeign && b.isForeign, "Precondition: both must take the verbatim path")
        XCTAssertEqual(a.id, b.id, "Same document, different arrival order — identity must not depend on rendering")
        XCTAssertEqual(a, b, "Structural equality is the basis the contract requires")
    }

    /// EDGE: an unknown field on an entry this build *can* model is NOT
    /// preserved. `init(wire:)` takes the modelled path whenever `type` and
    /// `visible` are well-formed, and `wireValue` then rebuilds from the three
    /// modelled fields. So never-prune covers unknown *types* and unknown
    /// *shapes*, but not unknown *fields on a known shape*.
    func test_unknownFieldOnAModelledEntry_isDroppedOnRoundTrip() {
        let incoming = AnyCodableValue.object([
            "type": .string("futureThing"),
            "visible": .bool(true),
            "unknownField": .object(["deep": .array([.int(1), .int(2)])])
        ])
        let item = LayoutItem(wire: incoming)

        XCTAssertFalse(item.isForeign, "Well-formed type/visible takes the modelled path")
        XCTAssertEqual(item.wireValue,
                       .object(["type": .string("futureThing"),
                                "visible": .bool(true),
                                "param": .string("")]),
                       "Documents the drop: unknownField does not survive this build's round trip")
    }

    // MARK: - Codable decode: absence is modelled, a wrong type is not

    // `decodeModelled` means to separate two different things: `param` being
    // *absent* (the documented none-case, which becomes "") from `param` being
    // *present with the wrong type* (an unmodellable shape, which must be kept
    // verbatim as `foreign` under the never-prune invariant). Its comment says
    // so outright — "which is the distinction that matters here".
    //
    // Under SE-0230 `try?` flattens, so `try? container.decodeIfPresent(...)`
    // is a single-level `String?` and both cases arrive as the same nil. The
    // guard then sends absence down the foreign path, where `type` reads as ""
    // and the entry renders nowhere. These three pin the distinction the
    // comment claims; the wrong-type case is the control that must stay green.

    func test_decode_treatsAbsentParamAsModelled_notForeign() throws {
        let data = Data(#"[{"type":"queue","visible":true}]"#.utf8)

        let items = try JSONDecoder().decode([LayoutItem].self, from: data)

        XCTAssertFalse(items[0].isForeign,
                       "An absent param is the documented none-case, not an unmodellable shape")
        XCTAssertEqual(items[0], LayoutItem("queue", visible: true, param: ""))
    }

    func test_decode_treatsExplicitNullParamAsModelled_notForeign() throws {
        let data = Data(#"[{"type":"queue","visible":true,"param":null}]"#.utf8)

        let items = try JSONDecoder().decode([LayoutItem].self, from: data)

        XCTAssertFalse(items[0].isForeign,
                       "decodeIfPresent reads an explicit null as absent; so must the caller")
        XCTAssertEqual(items[0], LayoutItem("queue", visible: true, param: ""))
    }

    /// EDGE: the control. A present-but-wrong-type `param` is genuinely not
    /// this build's to model, so it must still land as `foreign` — a fix that
    /// merely deletes the dead `?? ""` would pass the two above and break this.
    func test_decode_stillTreatsWrongTypeParamAsForeign() throws {
        let data = Data(#"[{"type":"queue","visible":true,"param":7}]"#.utf8)

        let items = try JSONDecoder().decode([LayoutItem].self, from: data)

        XCTAssertTrue(items[0].isForeign,
                      "A numeric param is an unmodellable shape and must be carried verbatim")
    }

    // MARK: - Helpers

    private static func isolatedDefaults() -> UserDefaults {
        let suite = "LayoutWireEncodingTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defaults.removePersistentDomain(forName: suite)
        return defaults
    }
}
