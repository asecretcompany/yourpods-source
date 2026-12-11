import XCTest

/// A test file that is not in the test target runs zero tests — and the run
/// still prints `** TEST SUCCEEDED **`.
///
/// This project's `.xcodeproj` has **no** `PBXFileSystemSynchronizedRootGroup`:
/// every source file is listed explicitly, and the list is regenerated from
/// `project.yml` by `xcodegen`. So a newly written test file is invisible to the
/// target until someone remembers to regenerate. Until then:
///
///   xcodebuild test -only-testing:YourPodsTests/TheNewClass
///   → ** TEST SUCCEEDED **        (having executed nothing at all)
///
/// That is the worst possible failure shape: the signal you added precisely
/// because you did not trust something silently ceases to exist, and reports
/// success. This was hit for real while writing `PerPodcastSpeedResolutionTests`
/// — eight assertions that should have been red came back green because the
/// class was not in the bundle.
///
/// The property pinned here is deliberately narrow and total: **every test file
/// contributes at least one runnable test.** One assertion catches all three
/// ways that breaks — the file is missing from the target, the file is in the
/// target but declares no test methods, or a `// MARK`-ed block of tests was
/// commented out wholesale.
///
/// Scope limit, stated rather than implied: this proves a class *can* run. It
/// says nothing about whether a test plan chooses to run it — a class skipped by
/// `Smoke` is still counted here, which is correct, because `Full` is the gate.
final class TestTargetMembershipGuardTests: XCTestCase {

    private func repoRoot() -> URL {
        var root = URL(fileURLWithPath: #filePath)
        root.deleteLastPathComponent()   // …/YourPodsTests
        root.deleteLastPathComponent()   // repo root
        return root
    }

    /// Strips `//` line comments and `/* */` block comments so a commented-out
    /// `func test_…` is not counted as a live test. Quote-aware, so a `//` inside
    /// a string literal (a URL) does not start a comment.
    private func strippingComments(_ source: String) -> String {
        var out = ""
        var chars = Array(source)
        var i = 0
        var inString = false
        var escaped = false
        var blockDepth = 0

        while i < chars.count {
            let c = chars[i]
            if blockDepth > 0 {
                if c == "/" && i + 1 < chars.count && chars[i + 1] == "*" { blockDepth += 1; i += 2; continue }
                if c == "*" && i + 1 < chars.count && chars[i + 1] == "/" { blockDepth -= 1; i += 2; continue }
                if c == "\n" { out.append(c) }
                i += 1; continue
            }
            if inString {
                out.append(c)
                if escaped { escaped = false }
                else if c == "\\" { escaped = true }
                else if c == "\"" { inString = false }
                i += 1; continue
            }
            if c == "\"" { inString = true; out.append(c); i += 1; continue }
            if c == "/" && i + 1 < chars.count && chars[i + 1] == "/" {
                while i < chars.count && chars[i] != "\n" { i += 1 }
                continue
            }
            if c == "/" && i + 1 < chars.count && chars[i + 1] == "*" { blockDepth = 1; i += 2; continue }
            out.append(c)
            i += 1
        }
        return out
    }

    private struct TestFile {
        let name: String
        let classes: [String]
        let testMethods: Int
    }

    /// Scans one test target's source directory. `YourPodsMacTests` is held to the same
    /// invariant as `YourPodsTests`: its files must be in the generated project too.
    private func scanTestFiles(in directory: String) throws -> [TestFile] {
        let dir = repoRoot().appendingPathComponent(directory)
        // Recursive on purpose. `contentsOfDirectory` is not: it would miss
        // Support/, Fixtures/ and Intents/ — 10 files — and a guard that walks a
        // narrower net than the thing it is checking is blind exactly where that
        // thing is blind. The web repo proved this the hard way: its first
        // orphan-file guard globbed the same patterns the test runner globbed,
        // so it inherited the runner's blind spot and passed the planted orphan.
        var urls: [URL] = []
        if let walker = FileManager.default.enumerator(at: dir, includingPropertiesForKeys: nil) {
            for case let file as URL in walker where file.pathExtension == "swift" {
                urls.append(file)
            }
        }

        let classPattern = try NSRegularExpression(pattern: #"(?m)^\s*(?:public\s+|final\s+|@MainActor\s+)*class\s+(\w+)\s*:\s*[^\n{]*XCTestCase"#)
        let methodPattern = try NSRegularExpression(pattern: #"(?m)^\s*(?:@MainActor\s+)?func\s+(test\w*)\s*\("#)

        return try urls.sorted(by: { $0.path < $1.path }).compactMap { url in
            let raw = try String(contentsOf: url, encoding: .utf8)
            let source = strippingComments(raw)
            let range = NSRange(source.startIndex..., in: source)

            let classes = classPattern.matches(in: source, range: range).compactMap { m -> String? in
                guard let r = Range(m.range(at: 1), in: source) else { return nil }
                return String(source[r])
            }
            guard !classes.isEmpty else { return nil }   // helpers/fixtures, not test files
            let methods = methodPattern.numberOfMatches(in: source, range: range)
            return TestFile(name: url.lastPathComponent, classes: classes, testMethods: methods)
        }
    }

    // MARK: - The invariant

    /// Every file declaring an `XCTestCase` subclass must be a member of the
    /// test target, or nothing in it ever runs.
    func test_everyTestFile_isAMemberOfTheTestTarget() throws {
        let pbxproj = try String(
            contentsOf: repoRoot().appendingPathComponent("YourPods.xcodeproj/project.pbxproj"),
            encoding: .utf8)

        let files = try scanTestFiles(in: "YourPodsTests")
        XCTAssertGreaterThan(files.count, 200,
            "only \(files.count) test files found — the directory walk is broken, and a guard that cannot fail is not evidence")
        let macFiles = try scanTestFiles(in: "YourPodsMacTests")
        XCTAssertGreaterThanOrEqual(macFiles.count, 1,
            "no Mac test files found in YourPodsMacTests — the directory walk is broken, and a guard that cannot fail is not evidence")

        let orphans = (files + macFiles).filter { !pbxproj.contains($0.name) }.map(\.name).sorted()
        XCTAssertTrue(orphans.isEmpty, """
        These test files exist on disk but are not in the generated project, so
        every test they declare silently does not run — and `-only-testing:`
        against them still prints ** TEST SUCCEEDED **:

          \(orphans.joined(separator: "\n  "))

        Run `xcodegen generate`, then restore the schemes it clobbers:
          git checkout -- YourPods.xcodeproj/xcshareddata/xcschemes/
        """)
    }

    /// A file in the target that declares no test methods is the same silence
    /// wearing a different hat.
    func test_everyTestFile_declaresAtLeastOneTest() throws {
        let files = try scanTestFiles(in: "YourPodsTests") + scanTestFiles(in: "YourPodsMacTests")
        let empty = files.filter { $0.testMethods == 0 }
            .map { "\($0.name)  (classes: \($0.classes.joined(separator: ", ")))" }
            .sorted()

        XCTAssertTrue(empty.isEmpty, """
        These files declare an XCTestCase subclass but contain no `func test…`,
        so they contribute nothing to any run:

          \(empty.joined(separator: "\n  "))

        Either add the tests, or delete the class so the count is honest.
        """)
    }
}
