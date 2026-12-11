import XCTest

/// Hard rule: every SQLite write routes through `safeSave()` / `StoreHealthProbe`,
/// both of which run inside a `SuspensionGuard` background-task assertion.
///
/// A raw `.save()` on any `ModelContext` opens a Core Data commit that holds the SQLite
/// write lock on the app-group store. If iOS suspends the process mid-commit it
/// kills it with `0xDEAD10CC`, and the crash stack lands wherever the write
/// happened to be (`ftruncate` in `walLimitSize`, `pwrite`, `fsync`) — which is
/// why the corpus never pointed back at the call site. A raw save also skips the
/// store-health probe and the `ObjCExceptionCatcher`/rollback in `safeSave()`,
/// and `try?` swallows the failure so the caller reports success either way.
///
/// The funnel only works if it is the *only* door. This scans the app sources for
/// `.save()` on any receiver — the rule is about the funnel, not about what the
/// context variable is called — so a new raw save cannot reappear the way
/// `AnnotationService`'s seven did.
final class RawSaveGuardTests: XCTestCase {

    /// The two files that implement the funnel and therefore must call through.
    /// (`ModelContext+SafeSave` performs the guarded save; `StoreHealthProbe`
    /// performs the raw write probe.)
    private static let allowedFiles: Set<String> = ["ModelContext+SafeSave.swift", "StoreHealthProbe.swift"]

    // MARK: - Scanner

    /// The line with its comment removed. `//` inside a string literal is not a
    /// comment — truncating there would blind the scanner to any code that
    /// follows a URL on the same line.
    private func code(in line: String) -> String {
        var code = ""
        var insideStringLiteral = false
        var escaped = false
        var previous: Character?
        for character in line {
            if insideStringLiteral {
                if escaped { escaped = false }
                else if character == "\\" { escaped = true }
                else if character == "\"" { insideStringLiteral = false }
            } else if character == "\"" {
                insideStringLiteral = true
            } else if character == "/", previous == "/" {
                code.removeLast()   // drop the first slash of the `//`
                break
            }
            code.append(character)
            previous = character
        }
        return code
    }

    /// One violation per line of real code calling `.save()` on anything, or calling
    /// `performSafeSave(`, the funnel's body without its `SuspensionGuard` assertion.
    ///
    /// Matching the receiver name (`modelContext`) would let `ctx.save()` or
    /// `container.mainContext.save()` through — the rule is about the funnel,
    /// not about what the variable is called. `safeSave()` / `guardedSave()`
    /// do not match: the capital `S` means they contain no `.save()`.
    private func rawSaveViolations(in source: String, file: String) -> [String] {
        var violations: [String] = []
        for (index, line) in source.components(separatedBy: "\n").enumerated()
        where code(in: line).contains(".save()") || code(in: line).contains("performSafeSave(") {
            violations.append("\(file):\(index + 1)")
        }
        return violations
    }

    /// Every Swift file under the iOS app target, minus the sanctioned funnel.
    /// Test fixtures under `YourPodsTests/` are deliberately out of scope — they
    /// build stores by hand and may save them directly.
    private func appSourceFiles() throws -> [(name: String, contents: String)] {
        // <repo>/YourPodsTests/RawSaveGuardTests.swift → <repo>
        let repoRoot = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        let sourceRoot = repoRoot.appendingPathComponent("YourPods/YourPods")
        let enumerator = try XCTUnwrap(
            FileManager.default.enumerator(at: sourceRoot, includingPropertiesForKeys: nil),
            "Could not enumerate \(sourceRoot.path) — scanner is misrooted, fix the path instead of skipping"
        )
        var files: [(name: String, contents: String)] = []
        for case let url as URL in enumerator where url.pathExtension == "swift" {
            guard !Self.allowedFiles.contains(url.lastPathComponent) else { continue }
            files.append((url.lastPathComponent, try String(contentsOf: url, encoding: .utf8)))
        }
        XCTAssertGreaterThan(files.count, 100,
                             "Only \(files.count) app sources found at \(sourceRoot.path) — scanner is misrooted, fix the path instead of skipping")
        return files
    }

    // MARK: - Scanner self-checks (prove the detector can fail)

    func test_scanner_flagsRawSave() {
        let bad = """
        modelContext.insert(annotation)
        try? modelContext.save()
        """
        XCTAssertEqual(rawSaveViolations(in: bad, file: "fixture"), ["fixture:2"])
    }

    func test_scanner_flagsSaveOnAnyReceiver() {
        // Renaming the variable must not be a way out of the rule.
        let bad = """
        try ctx.save()
        try container.mainContext.save()
        """
        XCTAssertEqual(rawSaveViolations(in: bad, file: "fixture"), ["fixture:1", "fixture:2"])
    }

    func test_EDGE_scanner_allowsSafeSaveAndCommentaryAboutTheRule() {
        let good = """
        /// `modelContext.save()` can trigger a WAL checkpoint mid-suspension.
        modelContext.insert(annotation)
        return modelContext.safeSave()  // never a raw modelContext.save()
        _ = store.guardedSave(storeURL: url)
        """
        XCTAssertEqual(rawSaveViolations(in: good, file: "fixture"), [])
    }

    func test_EDGE_scanner_readsPastAURLInsideAStringLiteral() {
        // Truncating at the first `//` would hide the call after the URL.
        let bad = """
        logger.info("posting to https://example.com/feed"); try ctx.save()
        """
        XCTAssertEqual(rawSaveViolations(in: bad, file: "fixture"), ["fixture:1"],
                       "`//` inside a string literal is not a comment")
    }

    /// `performSafeSave(saving:)` is the funnel's body without its `SuspensionGuard` assertion.
    /// Calling it from app code would be a guard-free save, so only the funnel file may name it.
    func test_scanner_flagsUnguardedPerformSafeSave() {
        let bad = """
        _ = ctx.performSafeSave(saving: commit)
        """
        XCTAssertEqual(rawSaveViolations(in: bad, file: "fixture"), ["fixture:1"])
    }

    // MARK: - Invariant: the funnel is the only door

    func test_noRawSaveOutsideSanctionedFunnel() throws {
        var violations: [String] = []
        for (name, contents) in try appSourceFiles() {
            violations.append(contentsOf: rawSaveViolations(in: contents, file: name))
        }
        XCTAssertEqual(violations, [], """
        Raw .save() outside the safeSave funnel — these writes can straddle
        suspension and get the process killed with 0xDEAD10CC:

          \(violations.sorted().joined(separator: "\n  "))

        Call modelContext.safeSave() (or guardedSave(storeURL:)) instead.
        """)
    }
}
