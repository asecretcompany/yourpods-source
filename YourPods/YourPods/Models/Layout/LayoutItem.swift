import Foundation

/// One entry in an ordered layout array — a Home section or a tab bar item.
///
/// `type` is a `String`, not a typed enum, and that is load-bearing. The
/// contract requires an unknown type (or a known type with an unrecognized
/// `param`) to be preserved verbatim and in position, so that a newer client
/// can add a section without an older one deleting it for every device the user
/// owns. A typed enum cannot hold a raw value it has no case for, so decoding
/// through one would drop exactly what must survive. Rendering maps `type` to
/// `HomeSectionType?` / `TabDestination?` and skips `nil`.
///
/// `param` is non-optional with `""` for none: both iOS and web diff these
/// arrays structurally, and an optional key makes deep equality fiddly on each
/// side for no benefit.
///
/// Hidden items keep their position — visibility is a flag, not a removal — so
/// toggling a section off and on again restores it where it was.
struct LayoutItem: Codable, Hashable, Identifiable {
    var type: String
    var visible: Bool
    var param: String

    /// The source entry, kept exactly as it arrived, when this build could not
    /// map it onto `type` / `visible` / `param` at all.
    ///
    /// The never-prune invariant is not only about unknown *types*: an entry
    /// with a numeric `type`, a string `visible`, or a numeric `param` is
    /// equally not this build's to delete. The server stores whatever it is
    /// handed and does not validate the shape, so such an entry is
    /// representable, and a client that drops (or normalizes) it deletes —
    /// or rewrites — the other client's data on its very next push. Coercing a
    /// non-string `param` to `""` was the worst of the three: it gave two
    /// distinct foreign entries the same identity, and reconciler rule 3 then
    /// collapsed them into one.
    ///
    /// A foreign entry is never rendered (its `type` is `""`, which matches no
    /// catalog entry, no `HomeSectionType` and no `TabDestination`) and never
    /// editable (the editors list only renderable rows). It exists purely to be
    /// carried through storage and handed back unchanged.
    ///
    /// ## Where never-prune stops
    ///
    /// This covers an unknown `type` and an unmodellable *shape*. It does NOT
    /// cover an extra **field on an entry this build can model**: `init(wire:)`
    /// takes the modelled path whenever `type` is a string and `visible` is a
    /// bool, and `wireValue` then rebuilds from the three modelled fields, so
    /// `{"type": "x", "visible": true, "newField": …}` round-trips without
    /// `newField`. The server preserving it does not save it — the next push
    /// from this build is what drops it.
    ///
    /// So extend this format by introducing a **new entry `type`**, never by
    /// adding a field to an existing one; an older build would silently delete
    /// the field for every device the user owns. That applies to a future iOS
    /// build as much as to the web client — version skew here is between any
    /// two writers, not just across platforms.
    ///
    /// Pinned by `LayoutWireEncodingTests.test_unknownFieldOnAModelledEntry_isDroppedOnRoundTrip`;
    /// closing the gap properly is tracked on the settings-contract side (it changes
    /// this type's storage model).
    private(set) var foreign: AnyCodableValue?

    init(_ type: String, visible: Bool, param: String = "") {
        self.type = type
        self.visible = visible
        self.param = param
        self.foreign = nil
    }

    /// An entry this build cannot model, preserved verbatim.
    init(foreign value: AnyCodableValue) {
        self.type = ""
        self.visible = false
        self.param = ""
        self.foreign = value
    }

    /// Whether this entry is a verbatim passthrough rather than a modelled one.
    var isForeign: Bool { foreign != nil }

    /// Identity is the (type, param) pair — that is the unit the catalog
    /// registers and the unit duplicates collapse on. `filter/unplayed` and
    /// `filter/downloaded` are two entries, not one.
    ///
    /// A foreign entry has no (type, param) to identify it by, so it is
    /// identified by its own content instead. Two byte-identical foreign
    /// entries genuinely ARE duplicates and rule 3 may collapse them; two
    /// different ones must not be, which is exactly what the old `param`
    /// coercion broke.
    var id: String {
        guard let foreign else { return "\(type)#\(param)" }
        return "\(Self.foreignIDPrefix)\(Self.fingerprint(foreign))"
    }

    /// U+001F UNIT SEPARATOR: not producible by a JSON `type` string that any
    /// client writes, so a foreign id can never be mistaken for a real one.
    private static let foreignIDPrefix = "\u{1F}foreign#"

    /// A stable, order-independent string for a JSON value, used only as an
    /// in-process identity. Never persisted, so it does not need to survive a
    /// relaunch — only to distinguish two values within one render pass.
    private static func fingerprint(_ value: AnyCodableValue) -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        if let data = try? encoder.encode(value), let text = String(data: data, encoding: .utf8) {
            return text
        }
        // Unreachable for anything that came out of a JSON decoder. Falls back
        // to a description rather than trapping; the cost of a collision here is
        // one deduplicated entry, not a crash.
        return String(describing: value)
    }

    // MARK: - Wire form

    /// This entry as a `PATCH /settings/profile` value.
    ///
    /// A foreign entry is handed back exactly as it arrived; anything else is
    /// rebuilt from the three modelled fields.
    var wireValue: AnyCodableValue {
        foreign ?? .object(["type": .string(type), "visible": .bool(visible), "param": .string(param)])
    }

    /// Decode one wire entry, preserving anything this build cannot model.
    ///
    /// A missing or explicitly-null `param` is the documented "none" and
    /// decodes as `""` — that is the one shape re-emitted in a different (but
    /// equivalent) form. Every other departure from the modelled shape falls
    /// through to the verbatim path.
    init(wire value: AnyCodableValue) {
        guard case .object(let fields) = value,
              case .string(let type)? = fields["type"],
              case .bool(let visible)? = fields["visible"] else {
            self.init(foreign: value)
            return
        }
        switch fields["param"] {
        case .none, .some(.null):
            self.init(type, visible: visible, param: "")
        case .some(.string(let param)):
            self.init(type, visible: visible, param: param)
        default:
            self.init(foreign: value)
        }
    }

    // MARK: - Codable

    private enum CodingKeys: String, CodingKey {
        case type, visible, param
    }

    /// Total, by design: one element this build cannot decode must never fail
    /// the decode of the array around it. `[LayoutItem]` decoding is
    /// all-or-nothing, so a throw here reset the user's entire stored layout to
    /// the platform seed — a silent wipe of every customization they made,
    /// triggered by a single entry a newer client wrote.
    init(from decoder: Decoder) throws {
        if let modelled = Self.decodeModelled(from: decoder) {
            self = modelled
        } else {
            self.init(foreign: try AnyCodableValue(from: decoder))
        }
    }

    private static func decodeModelled(from decoder: Decoder) -> LayoutItem? {
        guard let container = try? decoder.container(keyedBy: CodingKeys.self),
              let type = try? container.decode(String.self, forKey: .type),
              let visible = try? container.decode(Bool.self, forKey: .visible) else { return nil }
        // `decodeIfPresent` returns nil for absent *and* for explicit null, and
        // throws for a present value of the wrong type — which is the
        // distinction that matters here.
        //
        // It has to be do/catch, not `try?`. Under SE-0230 `try?` flattens an
        // already-Optional result, so `try? decodeIfPresent(...)` is a single
        // `String?` and a thrown type-mismatch becomes indistinguishable from a
        // decoded nil. Both then failed the guard, which sent a merely *absent*
        // param down the foreign path — where `type` reads as "" and the entry
        // renders nowhere. Pinned by `test_decode_treatsAbsentParamAsModelled_notForeign`.
        let param: String
        do {
            param = try container.decodeIfPresent(String.self, forKey: .param) ?? ""
        } catch {
            return nil
        }
        return LayoutItem(type, visible: visible, param: param)
    }

    func encode(to encoder: Encoder) throws {
        if let foreign {
            var single = encoder.singleValueContainer()
            try single.encode(foreign)
            return
        }
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(type, forKey: .type)
        try container.encode(visible, forKey: .visible)
        try container.encode(param, forKey: .param)
    }
}
