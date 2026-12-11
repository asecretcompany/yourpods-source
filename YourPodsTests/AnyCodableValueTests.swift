import XCTest
@testable import YourPods

/// `AnyCodableValue` is the settings-payload value type. Until it understood
/// arrays and objects, ANY array-valued key on the server made the whole
/// `GET /settings/profile` decode throw — which the orchestrator catches and
/// treats as "no server view", so the device silently stopped receiving every
/// setting, not just the new one. These tests pin the fix.
final class AnyCodableValueTests: XCTestCase {

    private func roundTrip(_ value: AnyCodableValue) throws -> AnyCodableValue {
        let data = try JSONEncoder().encode(value)
        return try JSONDecoder().decode(AnyCodableValue.self, from: data)
    }

    // MARK: - Array

    func test_array_roundTrips() throws {
        let value = AnyCodableValue.array([.string("a"), .int(1), .bool(true), .null])
        XCTAssertEqual(try roundTrip(value), value)
    }

    func test_arrayOfObjects_roundTrips() throws {
        let value = AnyCodableValue.array([
            .object(["type": .string("recentlyUpdated"), "visible": .bool(true), "param": .string("")]),
            .object(["type": .string("filter"), "visible": .bool(false), "param": .string("unplayed")])
        ])
        XCTAssertEqual(try roundTrip(value), value)
    }

    // MARK: - Object

    func test_object_roundTrips() throws {
        let value = AnyCodableValue.object(["k": .string("v"), "n": .int(3)])
        XCTAssertEqual(try roundTrip(value), value)
    }

    func test_nestedObjectInsideArrayInsideObject_roundTrips() throws {
        let value = AnyCodableValue.object(["outer": .array([.object(["inner": .double(1.5)])])])
        XCTAssertEqual(try roundTrip(value), value)
    }

    // MARK: - Structural equality

    /// `settingValuesEqual` compares with `x == y`. Swift synthesizes structural
    /// equality for a `Hashable` enum with collection payloads, so this is free —
    /// but it is load-bearing for the sparse diff and must be pinned.
    func test_arrayEquality_isElementwise_andOrderSignificant() {
        let a = AnyCodableValue.array([.string("x"), .string("y")])
        let b = AnyCodableValue.array([.string("x"), .string("y")])
        let c = AnyCodableValue.array([.string("y"), .string("x")])
        XCTAssertEqual(a, b, "identical arrays must compare equal by value")
        XCTAssertNotEqual(a, c, "array order is significant")
    }

    func test_objectEquality_isKeyOrderInsensitive() {
        let a = AnyCodableValue.object(["one": .int(1), "two": .int(2)])
        let b = AnyCodableValue.object(["two": .int(2), "one": .int(1)])
        XCTAssertEqual(a, b, "object key order must not affect equality")
    }

    func test_settingValuesEqual_treatsIdenticalArraysAsEqual() {
        let a = AnyCodableValue.array([.object(["type": .string("home"), "visible": .bool(true)])])
        let b = AnyCodableValue.array([.object(["type": .string("home"), "visible": .bool(true)])])
        XCTAssertTrue(SettingsManager.settingValuesEqual(a, b))
    }

    // MARK: - EDGE: decode ordering

    /// A JSON array of numbers must decode as `.array`, not be mistaken for a
    /// scalar. Ordering inside `init(from:)` is what guarantees this.
    func test_arrayOfNumbers_decodesAsArray() throws {
        let data = Data("[1,2,3]".utf8)
        let decoded = try JSONDecoder().decode(AnyCodableValue.self, from: data)
        XCTAssertEqual(decoded, .array([.int(1), .int(2), .int(3)]))
    }

    /// Scalars must keep decoding exactly as before — this is the regression
    /// guard on the existing five cases.
    func test_scalars_stillDecodeUnchanged() throws {
        XCTAssertEqual(try JSONDecoder().decode(AnyCodableValue.self, from: Data("true".utf8)), .bool(true))
        XCTAssertEqual(try JSONDecoder().decode(AnyCodableValue.self, from: Data("7".utf8)), .int(7))
        XCTAssertEqual(try JSONDecoder().decode(AnyCodableValue.self, from: Data("1.5".utf8)), .double(1.5))
        XCTAssertEqual(try JSONDecoder().decode(AnyCodableValue.self, from: Data("\"s\"".utf8)), .string("s"))
        XCTAssertEqual(try JSONDecoder().decode(AnyCodableValue.self, from: Data("null".utf8)), .null)
    }

    // MARK: - Scenario: the failure this fixes

    /// The real-world shape: a profile payload carrying an array-valued key must
    /// decode whole. Before the fix this threw and took every other setting with it.
    func test_profileSettingsWithArrayKey_decodesWithoutThrowing() throws {
        let json = """
        {"profileName":"default","payload":{"playbackSpeed":1.5,"homeSections":[{"type":"recentlyUpdated","visible":true,"param":""}]},"updatedAt":null}
        """
        let settings = try JSONDecoder().decode(ProProfileSettings.self, from: Data(json.utf8))
        XCTAssertEqual(settings.resolvedPayload["playbackSpeed"], .double(1.5),
                       "an unrelated scalar key must survive alongside an array key")
        guard case .array(let items)? = settings.resolvedPayload["homeSections"] else {
            return XCTFail("homeSections did not decode as an array")
        }
        XCTAssertEqual(items.count, 1)
    }
}
