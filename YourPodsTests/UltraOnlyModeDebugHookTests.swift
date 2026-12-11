import XCTest
@testable import YourPods

/// The DEBUG launch argument that sets or clears the Ultra-only mode on the simulator. The hook goes through the
/// resolver, so each row reads the mode back from the world the resolver reads. The source scans pin what no test can reach:
/// the hook is compiled out of Release, and the app root calls it once, behind `attachesSyncProfile`.
@MainActor
final class UltraOnlyModeDebugHookTests: XCTestCase {

    private typealias Hook = UltraOnlyModeDebugHook

    private static let yourPods = UltraOnlyWireWorld.yourPods
    private static let gPodder = UltraOnlyWireWorld.gPodder
    private static let secondYourPods = ServerProfile(name: "Second", baseUrl: "https://sync.yourpods.app", username: "other@example.com",
                                                      profileType: .yourpodsPro)
    /// A gPodder profile on the YourPods profile's own host: the combination the resolver refuses.
    private static let gPodderOnYourPodsHost = ServerProfile(name: "Same host", baseUrl: "https://sync.yourpods.app", username: "user",
                                                             profileType: .gpodder)

    // MARK: - request(in:)

    func test_request_table() {
        let rows: [(arguments: [String], expected: Hook.Request?)] = [
            ([], nil),
            (["-ultraOnlyMode", "on"], .on),
            (["YourPods", "-ultraOnlyMode", "on", "-other"], .on),
            (["-ultraOnlyMode", "off"], .off),
            (["-ultraOnlyMode", "maybe"], nil),
            (["-ultraOnlyMode", ""], nil),
            (["-ultraOnlyMode"], nil),
            (["on", "-ultraOnlyMode"], nil),
            (["-ultraOnlyMode", "-ultraOfferPreview", "on"], nil),
            (["-ultraOfferPreview", "on"], nil),
        ]
        for row in rows {
            XCTAssertEqual(Hook.request(in: row.arguments), row.expected, "\(row.arguments)")
        }
    }

    // MARK: - apply(_:accounts:saved:)

    func test_apply_table() {
        let rows: [(name: String, request: Hook.Request, active: ServerProfile?, saved: [ServerProfile], mode: String?, expected: String?)] = [
            ("on: gPodder active, one YourPods saved sets the mode", .on, Self.gPodder, [Self.gPodder, Self.yourPods], nil, Self.yourPods.id),
            ("on: Vault active (no profile) sets the mode", .on, nil, [Self.yourPods], nil, Self.yourPods.id),
            ("on: the YourPods profile is active, the resolver refuses", .on, Self.yourPods, [Self.yourPods], nil, nil),
            ("on: no YourPods profile saved", .on, Self.gPodder, [Self.gPodder], nil, nil),
            ("EDGE: on: several YourPods profiles saved, none is chosen", .on, Self.gPodder,
             [Self.gPodder, Self.yourPods, Self.secondYourPods], nil, nil),
            ("EDGE: on: a gPodder profile on the YourPods host, the resolver refuses", .on, Self.gPodderOnYourPodsHost,
             [Self.gPodderOnYourPodsHost, Self.yourPods], nil, nil),
            ("EDGE: on: the mode already names the profile", .on, Self.gPodder, [Self.gPodder, Self.yourPods],
             Self.yourPods.id, Self.yourPods.id),
            ("off: clears the mode", .off, Self.gPodder, [Self.gPodder, Self.yourPods], Self.yourPods.id, nil),
            ("EDGE: off: the mode is already absent", .off, Self.gPodder, [Self.gPodder, Self.yourPods], nil, nil),
        ]
        for row in rows {
            let world = UltraOnlyWireWorld(active: row.active, saved: row.saved, mode: row.mode)
            Hook.apply(row.request, accounts: world.resolver(), saved: row.saved)
            XCTAssertEqual(world.mode, row.expected, row.name)
        }
    }

    /// The mode set here reaches the same hook the screen's choice does: `onChange(.mode)` fires once, and not at all on a refusal.
    func test_apply_firesTheResolversModeChange_onlyWhenTheModeChanges() {
        let world = UltraOnlyWireWorld(active: Self.gPodder, saved: [Self.gPodder, Self.yourPods], mode: nil)
        let accounts = world.resolver()
        var changes: [UltraAccountResolver.Change] = []
        accounts.onChange = { changes.append($0) }

        Hook.apply(.on, accounts: accounts, saved: world.saved)
        XCTAssertEqual(changes, [.mode])
        XCTAssertEqual(accounts.ultraOnlyAccount?.profileID, Self.yourPods.id)

        Hook.apply(.off, accounts: accounts, saved: world.saved)
        XCTAssertEqual(changes, [.mode, .mode])
        XCTAssertNil(accounts.ultraOnlyAccount)

        let refused = UltraOnlyWireWorld(active: Self.yourPods, saved: [Self.yourPods], mode: nil).resolver()
        refused.onChange = { changes.append($0) }
        Hook.apply(.on, accounts: refused, saved: [Self.yourPods])
        XCTAssertEqual(changes, [.mode, .mode], "a refusal changes nothing and tells nobody")
    }

    // MARK: - Source scans

    private func source(_ path: String) throws -> String {
        var root = URL(fileURLWithPath: #filePath)
        root.deleteLastPathComponent()
        root.deleteLastPathComponent()
        return try String(contentsOf: root.appendingPathComponent(path), encoding: .utf8)
    }

    func test_theHookFile_isEntirelyInsideIfDebug() throws {
        let lines = try source("YourPods/YourPods/Views/Ultra/UltraOnlyModeDebugHook.swift")
            .split(separator: "\n", omittingEmptySubsequences: true)
            .map { $0.trimmingCharacters(in: .whitespaces) }
        XCTAssertEqual(lines.first, "#if DEBUG", "the file must open with #if DEBUG, before its imports")
        XCTAssertEqual(lines.last, "#endif", "the file must close with the #endif of that #if DEBUG")
        XCTAssertEqual(lines.filter { $0.hasPrefix("#if") }.count, 1, "one conditional, so the last #endif closes the first #if DEBUG")
        XCTAssertEqual(lines.filter { $0.hasPrefix("#endif") }.count, 1)
    }

    func test_theAppRootCall_isOne_insideIfDebug_behindAttachesSyncProfile_andAfterTheModeHookIsWired() throws {
        let app = try source("YourPods/YourPods/YourPodsApp.swift")
        XCTAssertEqual(app.components(separatedBy: "UltraOnlyModeDebugHook.apply(").count - 1, 1, "exactly one call")
        XCTAssertEqual(app.components(separatedBy: "UltraOnlyModeDebugHook.request(").count - 1, 1, "exactly one read of the argument")
        let call = try XCTUnwrap(app.range(of: "UltraOnlyModeDebugHook.apply("))
        let before = app[..<call.lowerBound]
        // The conditional that opens around the call: the last `#if` line before it must be `#if DEBUG` and still be open.
        let conditionals = before.split(separator: "\n").map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { $0.hasPrefix("#if") || $0.hasPrefix("#endif") }
        XCTAssertEqual(conditionals.last, "#if DEBUG", "the call is not inside a `#if DEBUG` that is still open")
        let open = try XCTUnwrap(before.range(of: "#if DEBUG", options: .backwards))
        let insideDebug = before[open.upperBound...]
        XCTAssertTrue(insideDebug.contains("if attachesSyncProfile"), "the call is not behind `if attachesSyncProfile`")
        let onChange = try XCTUnwrap(app.range(of: "ultraAccounts.onChange ="))
        XCTAssertLessThan(onChange.lowerBound, open.lowerBound, "the call comes after `ultraAccounts.onChange` is wired")
    }
}
