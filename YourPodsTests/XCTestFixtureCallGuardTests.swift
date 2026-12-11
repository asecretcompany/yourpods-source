// YourPodsTests/XCTestFixtureCallGuardTests.swift
import XCTest

/// A test that calls its own `setUp()` / `tearDown()` directly must reach its override.
///
/// Swift picks the overload by context, not by what the class overrides:
/// - in a synchronous function, a bare `setUp()` is XCTestCase's synchronous method;
/// - after `await`, it's the `async throws` one.
///
/// XCTestCase's versions are empty, so a mismatch compiles with no diagnostic and resets
/// nothing. Merging main into the Swift 6 branch hit this twice: main's
/// synchronous `resetFixture() { tearDown(); setUp() }` met overrides the branch had made
/// async, and table row 2 ran on row 1's state.
///
/// The rule applies per class. The scanner splits each file at column-0 type declarations,
/// as scripts/run_gate.py does.
/// - An awaited direct call needs an `async` override of that method in the same class.
/// - A bare one needs a synchronous override.
/// - A direct call with no override reaches the empty base: always a violation.
final class XCTestFixtureCallGuardTests: XCTestCase {

    /// Scans one file's text. Only code is searched: `//` comments, `/* */` block comments, the
    /// bodies of multi-line string literals (`"""`, and raw `#"""`) and the contents of
    /// single-line string literals are text, so a fixture or a message that names `setUp()`
    /// isn't a call. That is what lets this guard scan its own file with no file-name exemption.
    /// Line numbers still count every line.
    static func violations(in source: String, file: String) -> [String] {
        // Locals, not statics: Regex isn't Sendable, so a static one is a mode-6 error.
        let typeDeclaration = /^(?:@\w+(?:\([^)]*\))?\s+|(?:final|public|open|internal|private|fileprivate)\s+)*(?:class|struct|enum|extension|actor)\s/
        let multilineOpener = /(#*)"""\s*$/    // `"""` or `#"""` ending a line opens a literal
        let stringLiteral = /"(?:\\.|[^"\\])*"/
        var out: [String] = []
        var chunk: [(number: Int, code: String)] = []
        var inBlockComment = false
        var literalCloser: String?    // the delimiter that ends the open multi-line literal
        for (index, raw) in source.components(separatedBy: "\n").enumerated() {
            let trimmed = raw.trimmingCharacters(in: .whitespaces)
            if let closer = literalCloser {
                if trimmed.hasPrefix(closer) { literalCloser = nil }
                continue
            }
            if inBlockComment {
                if raw.contains("*/") { inBlockComment = false }
                continue
            }
            if trimmed.hasPrefix("/*"), !trimmed.contains("*/") {
                inBlockComment = true
                continue
            }
            if let opener = raw.firstMatch(of: multilineOpener),
               !String(raw[..<opener.range.lowerBound]).replacing(stringLiteral, with: "").contains("//") {
                literalCloser = "\"\"\"\(opener.1)"
            }
            let uncommented = raw.components(separatedBy: "//").first ?? ""
            let code = uncommented.replacing(stringLiteral, with: "\"\"")
            if code.firstMatch(of: typeDeclaration) != nil {
                out += check(chunk, file: file)
                chunk = []
            }
            chunk.append((index + 1, code))
        }
        return out + check(chunk, file: file)
    }

    private static func check(_ lines: [(number: Int, code: String)], file: String) -> [String] {
        var overrideIsAsync: [String: Bool] = [:]
        for line in lines {
            for name in ["setUp", "tearDown"] where line.code.contains("override func \(name)()") {
                overrideIsAsync[name] = line.code.contains("async")
            }
        }
        var out: [String] = []
        for line in lines {
            for name in ["setUp", "tearDown"] {
                for awaited in directCalls(of: name, in: line.code) {
                    let site = "\(file):\(line.number)"
                    switch (awaited, overrideIsAsync[name]) {
                    case (_, nil):
                        out.append("\(site): calls \(name)() but the class doesn't override it — the call runs XCTestCase's empty \(name)")
                    case (true, false?):
                        out.append("\(site): awaits \(name)() but the override is synchronous — the call runs XCTestCase's empty async \(name)")
                    case (false, true?):
                        out.append("\(site): calls \(name)() without await but the override is async — the call runs XCTestCase's empty synchronous \(name)")
                    default:
                        break
                    }
                }
            }
        }
        return out
    }

    /// Direct calls of `name()` on one line: `setUp()` or `self.setUp()`, never `super.setUp()`
    /// or the declaration. Each element says whether that call is awaited.
    static func directCalls(of name: String, in code: String) -> [Bool] {
        guard !code.contains("func \(name)(") else { return [] }
        var result: [Bool] = []
        var searchStart = code.startIndex
        while let range = code.range(of: "\(name)()", range: searchStart..<code.endIndex) {
            var before = String(code[..<range.lowerBound])
            if before.hasSuffix("self.") { before.removeLast("self.".count) }
            let joinsAnIdentifier = before.last.map { $0.isLetter || $0.isNumber || $0 == "_" || $0 == "." } ?? false
            if !joinsAnIdentifier {
                result.append(before.trimmingCharacters(in: .whitespaces).hasSuffix("await"))
            }
            searchStart = range.upperBound
        }
        return result
    }

    func test_scanner_flagsEachMismatch_andAcceptsTheMatchingShapes() {
        let rows: [(name: String, source: String, expected: Int)] = [
            ("main's bug: sync reset, async overrides", """
            final class A: XCTestCase {
                override func setUp() async throws { try await super.setUp() }
                override func tearDown() async throws { try await super.tearDown() }
                private func resetFixture() { tearDown(); setUp() }
            }
            """, 2),
            ("the fix: awaited reset, async overrides", """
            final class A: XCTestCase {
                override func setUp() async throws { try await super.setUp() }
                override func tearDown() async throws { try await super.tearDown() }
                private func resetFixture() async throws { try await tearDown(); try await setUp() }
            }
            """, 0),
            ("sync overrides, sync reset", """
            final class A: XCTestCase {
                override func setUp() { super.setUp() }
                override func tearDown() { super.tearDown() }
                private func resetFixture() { tearDown(); setUp() }
            }
            """, 0),
            ("the inverse bug: awaited call, sync override", """
            final class A: XCTestCase {
                override func setUp() { super.setUp() }
                func test_x() async throws { try await setUp() }
            }
            """, 1),
            ("self.setUp() is a direct call", """
            final class A: XCTestCase {
                override func setUp() async throws { try await super.setUp() }
                func reset() { self.setUp() }
            }
            """, 1),
            ("no override: a direct call reaches the empty base", """
            final class A: XCTestCase {
                func reset() { setUp() }
            }
            """, 1),
            ("two classes in one file: only the second is wrong", """
            final class A: XCTestCase {
                override func setUp() { super.setUp() }
                func reset() { setUp() }
            }
            final class B: XCTestCase {
                override func setUp() async throws { try await super.setUp() }
                func reset() { setUp() }
            }
            """, 1),
            ("comments and the declarations are not calls", """
            final class A: XCTestCase {
                // resetFixture() used to call setUp() directly
                override func setUp() async throws { try await super.setUp() }
            }
            """, 0),
            ("a call inside a string literal is text", #"""
            final class A: XCTestCase {
                override func setUp() async throws { try await super.setUp() }
                func a() -> String { "a bare setUp() in a single-line literal" }
                func b() -> String { """
                    a bare setUp() in a multi-line literal
                    """ }
            }
            """#, 0),
        ]
        for row in rows {
            XCTAssertEqual(Self.violations(in: row.source, file: "F.swift").count, row.expected,
                           "\(row.name): \(Self.violations(in: row.source, file: "F.swift"))")
        }
    }

    func test_noTestCallsTheWrongSetUpOrTearDown() throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        var found: [String] = []
        // A floor per root: a misrooted YourPodsMacTests (3 files today) would otherwise hide under
        // YourPodsTests' count. FileManager hands back an empty enumerator, not nil, for a missing
        // directory, so the count is the check that fires.
        for (dir, floor) in [("YourPodsTests", 400), ("YourPodsMacTests", 0)] {
            let walker = try XCTUnwrap(
                FileManager.default.enumerator(at: root.appendingPathComponent(dir), includingPropertiesForKeys: nil),
                "Could not enumerate \(dir) — the guard is misrooted")
            var scanned = 0
            for case let url as URL in walker where url.pathExtension == "swift" {
                scanned += 1
                found += Self.violations(in: try String(contentsOf: url, encoding: .utf8), file: url.lastPathComponent)
            }
            XCTAssertGreaterThan(scanned, floor, "Only \(scanned) test sources scanned under \(dir) — the guard is misrooted")
        }
        XCTAssertTrue(found.isEmpty, """
            A direct setUp()/tearDown() call reaches XCTestCase's empty method instead of the \
            override. Match the call to the override: await it when the override is async:
            \(found.joined(separator: "\n"))
            """)
    }
}
