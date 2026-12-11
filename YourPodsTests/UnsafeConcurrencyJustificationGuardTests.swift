import XCTest

/// Every `nonisolated(unsafe)` and `@unchecked Sendable` is a promise the compiler
/// stops checking. Swift 6 mode makes them the only way to silence a data-race error,
/// so each one must say *why* it is safe, in a `// Concurrency-safety:` comment on the
/// same line or within the three lines above it. A reviewer can then check the
/// reason; a bare escape hatch can only be trusted.
///
/// Construct-scoped: the comment must sit next to the construct it justifies, not
/// anywhere in the file — a file-level comment would silently cover every later
/// addition, turning the guard's file scope into an allowlist.
final class UnsafeConcurrencyJustificationGuardTests: XCTestCase {

    static let marker = "// Concurrency-safety:"
    static let constructs = ["nonisolated(unsafe)", "@unchecked Sendable"]

    /// Returns "file:line: text" for every unjustified construct in `source`.
    func violations(in source: String, file: String) -> [String] {
        let lines = source.components(separatedBy: "\n")
        var out: [String] = []
        for (index, line) in lines.enumerated() {
            let code = line.components(separatedBy: "//").first ?? line
            guard Self.constructs.contains(where: code.contains) else { continue }
            let window = lines[max(0, index - 3)...index]
            if !window.contains(where: { $0.contains(Self.marker) }) {
                out.append("\(file):\(index + 1): \(line.trimmingCharacters(in: .whitespaces))")
            }
        }
        return out
    }

    // MARK: - Scanner self-checks (positive controls)

    func test_scanner_flagsBareNonisolatedUnsafe() {
        let src = "final class A {\n    nonisolated(unsafe) static var shared = A()\n}"
        XCTAssertEqual(violations(in: src, file: "A.swift").count, 1)
    }

    func test_scanner_flagsBareUncheckedSendable() {
        XCTAssertEqual(violations(in: "final class B: @unchecked Sendable {}", file: "B.swift").count, 1)
    }

    func test_scanner_acceptsJustificationWithinThreeLinesAbove() {
        let src = """
        // Concurrency-safety: written once in init, read-only afterwards.
        //
        nonisolated(unsafe) static let formatter = ISO8601DateFormatter()
        """
        XCTAssertTrue(violations(in: src, file: "C.swift").isEmpty)
    }

    func test_EDGE_scanner_rejectsJustificationFourLinesAbove() {
        let src = "// Concurrency-safety: too far away\n\n\n\nnonisolated(unsafe) static let x = 1"
        XCTAssertEqual(violations(in: src, file: "D.swift").count, 1)
    }

    func test_EDGE_scanner_ignoresTheConstructInsideAComment() {
        XCTAssertTrue(violations(in: "// we removed a nonisolated(unsafe) here", file: "E.swift").isEmpty)
    }

    // MARK: - The repo

    func test_everyUnsafeConcurrencyConstructIsJustified() throws {
        let repo = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        // YourPodsTests and YourPodsMacTests are out of scope by decision. When
        // this guard was written, YourPodsTests held 186 construct lines in 65 files, comments and justified
        // ones included; 175 of them, in 62 files, had no justification, mostly fakes' statics.
        // Tests don't ship, and this guard is for shipped code. Mac-only app code is in scope:
        // it lives in YourPods/YourPods/Mac, under the first root.
        let roots = ["YourPods/YourPods", "YourPodsWidgets", "YourPodsWatch", "YourPodsComplication"]
        var scanned = 0
        var found: [String] = []
        for root in roots {
            let dir = repo.appendingPathComponent(root)
            guard let walker = FileManager.default.enumerator(at: dir, includingPropertiesForKeys: nil) else {
                XCTFail("Could not enumerate \(dir.path) — scanner is misrooted, fix the path instead of skipping")
                continue
            }
            for case let url as URL in walker where url.pathExtension == "swift" {
                scanned += 1
                found += violations(in: try String(contentsOf: url, encoding: .utf8),
                                    file: root + "/" + url.lastPathComponent)
            }
        }
        // Sanity floor, not a target: 267 sources across these roots when this was written (244 in
        // YourPods/YourPods). A misrooted scanner finds none, so 200 still catches that.
        XCTAssertGreaterThan(scanned, 200, "Only \(scanned) sources scanned — scanner is misrooted")
        XCTAssertTrue(found.isEmpty, """
            \(found.count) unsafe-concurrency construct(s) without a `\(Self.marker)` reason \
            on the same line or within 3 lines above. Prefer a real fix (let, Sendable, \
            @MainActor, a lock); if the escape hatch is right, say why:
            \(found.joined(separator: "\n"))
            """)
    }
}
