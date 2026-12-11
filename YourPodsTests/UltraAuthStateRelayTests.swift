import XCTest
@testable import YourPods

/// A sign-out the Firebase SDK forces (a revoked or expired refresh token) passes none of the app's own sign-out sites, so the Ultra
/// account resolver hears of it through an auth-state listener instead. The relay turns the listener's
/// stream of emails into "the signed-in user changed", and nothing else: it never signs anyone out.
@MainActor
final class UltraAuthStateRelayTests: XCTestCase {

    // MARK: - The relay

    /// The first call is the listener's registration (Firebase calls it at once with the current user): it records and fires
    /// nothing. After it, only a change of user fires: the same address in another case or with spaces is the same user, and nil
    /// (nobody signed in) differs from every address.
    func test_theRelay_firesOnlyWhenTheSignedInUserChanges() {
        var fires = 0
        let relay = UltraAuthStateRelay { fires += 1 }
        let calls: [(email: String?, firesAfter: Int)] = [
            ("a@x.com", 0),
            ("A@x.com ", 0),
            (nil, 1),
            (nil, 1),
            ("a@x.com", 2),
        ]
        for (index, call) in calls.enumerated() {
            relay.authStateChanged(email: call.email)
            XCTAssertEqual(fires, call.firesAfter, "after call \(index + 1) (\(call.email ?? "nil"))")
        }
    }

    /// Another account signing in, and nobody signed in at the first call, are changes too.
    func test_theRelay_firesForAnotherAccount_andForASignInAfterNobody() {
        var fires = 0
        let relay = UltraAuthStateRelay { fires += 1 }
        relay.authStateChanged(email: nil)
        XCTAssertEqual(fires, 0, "the first call only records")
        relay.authStateChanged(email: "a@x.com")
        XCTAssertEqual(fires, 1, "a sign-in after nobody")
        relay.authStateChanged(email: "b@x.com")
        XCTAssertEqual(fires, 2, "another account")
    }

    // MARK: - The app's wiring

    /// One listener, registered only where a launch attaches a sync profile: a Mac test host is the developer's real app, and
    /// registers nothing.
    func test_theApp_registersTheListenerOnce_behindAttachesSyncProfile() throws {
        let code = try Self.appCode()
        let call = "FirebaseAuthProvider.observeAuthState"
        XCTAssertEqual(code.components(separatedBy: call).count - 1, 1, "the app registers the auth-state listener exactly once")
        let site = try XCTUnwrap(code.range(of: call)).lowerBound
        let enclosed = try Self.blocks(openedBy: "if attachesSyncProfile {", in: code).contains { $0.contains(site) }
        XCTAssertTrue(enclosed, "the registration sits inside an `if attachesSyncProfile {` block")
    }

    /// Control: the enclosure check finds a planted call inside the block and not one after it.
    func test_theEnclosureCheck_seesOnlyACallInsideTheBlock() throws {
        let inside = "if attachesSyncProfile {\n    let x = { 1 }\n    f()\n}\n"
        let after = "if attachesSyncProfile {\n    g()\n}\nf()\n"
        for (source, expected) in [(inside, true), (after, false)] {
            let site = try XCTUnwrap(source.range(of: "f()")).lowerBound
            XCTAssertEqual(try Self.blocks(openedBy: "if attachesSyncProfile {", in: source).contains { $0.contains(site) },
                           expected, source)
        }
    }

    // MARK: - Helpers

    private enum ScanError: Error { case unclosed(String) }

    /// `YourPodsApp.swift` with comments and string text blanked.
    private static func appCode() throws -> String {
        var root = URL(fileURLWithPath: #filePath)
        root.deleteLastPathComponent()
        root.deleteLastPathComponent()
        let source = try String(contentsOf: root.appendingPathComponent("YourPods/YourPods/YourPodsApp.swift"), encoding: .utf8)
        return String(SourceScanning.masked(source))
    }

    /// The ranges of every block opened by `opener` (its last character is the `{`), each through its closing brace.
    private static func blocks(openedBy opener: String, in text: String) throws -> [Range<String.Index>] {
        var result: [Range<String.Index>] = []
        var searchFrom = text.startIndex
        while let found = text.range(of: opener, range: searchFrom..<text.endIndex) {
            let open = text.index(before: found.upperBound)
            var depth = 0
            var index = open
            var close: String.Index?
            while index < text.endIndex {
                if text[index] == "{" { depth += 1 }
                if text[index] == "}" {
                    depth -= 1
                    if depth == 0 { close = index; break }
                }
                index = text.index(after: index)
            }
            guard let close else { throw ScanError.unclosed(opener) }
            result.append(found.lowerBound..<close)
            searchFrom = found.upperBound
        }
        return result
    }
}
