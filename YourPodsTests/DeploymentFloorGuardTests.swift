import XCTest

/// Guards against availability annotations that can never be false.
///
/// The floors in `project.yml` are the source of truth: iOS 18.0, watchOS 10.0,
/// macOS 26.0. An `@available` attribute or `#available` check naming only
/// platforms at or below their floor is dead — the compiler already guarantees
/// the API is there. Dead guards are not merely noise: an `#available`
/// else-branch reads as a live fallback path, so the next person maintains code
/// that has not executed since the floor moved. That is what
/// `PlaybackWidget.swift` looked like when the macOS floor was raised on
/// 2026-08-31 — three `@ViewBuilder` helpers whose comments still said
/// "deployment target iOS 17".
///
/// **Per-platform, not per-annotation.** An annotation is dead only when *every*
/// platform it names is at or below that platform's floor. `#available(iOS 26.0,
/// watchOS 26.0, macOS 26.0, *)` in `YourPodsGlass.swift` is dead for macOS and
/// live for iOS and watchOS, so it stays — flagging it would be wrong.
///
/// Scope limit: this reads source text, so it sees annotations, not semantics.
/// It cannot tell you that a *live* guard's else-branch is unreachable for some
/// other reason, and it does not look at SPM dependencies.
final class DeploymentFloorGuardTests: XCTestCase {

    // MARK: - Floors

    struct Version: Comparable, CustomStringConvertible {
        let major: Int, minor: Int
        init(_ major: Int, _ minor: Int) { self.major = major; self.minor = minor }
        init?(parsing text: String) {
            let parts = text.split(separator: ".")
            guard let major = Int(parts.first ?? "") else { return nil }
            self.major = major
            self.minor = parts.count > 1 ? (Int(parts[1]) ?? 0) : 0
        }
        static func < (a: Version, b: Version) -> Bool {
            a.major != b.major ? a.major < b.major : a.minor < b.minor
        }
        var description: String { "\(major).\(minor)" }
    }

    /// Platform name (as written in an availability annotation) → floor.
    /// `iOSApplicationExtension` and `macCatalyst` track the iOS floor.
    private static let floors: [String: Version] = [
        "iOS": Version(18, 0),
        "iOSApplicationExtension": Version(18, 0),
        "macCatalyst": Version(18, 0),
        "watchOS": Version(10, 0),
        "watchOSApplicationExtension": Version(10, 0),
        "macOS": Version(26, 0),
        "macOSApplicationExtension": Version(26, 0),
    ]

    // MARK: - Scanner

    /// One availability annotation found in source.
    struct Annotation {
        let text: String
        let platforms: [(name: String, version: Version)]
    }

    /// Strips `//` line comments and `/* */` block comments so prose describing a
    /// *removed* guard is not read as a live one. Without this the guard fires on
    /// its own fix: the comment left behind at a cleanup site ("this was an
    /// `#available(iOS 18.0, *)` check") scans identically to the code it replaced.
    ///
    /// Scope limit: `//` inside a string literal on the same line ends the scan of
    /// that line early. Harmless here — an availability annotation is never inside
    /// a string in production code, and this class's own fixtures are excluded.
    func strippingComments(_ source: String) -> String {
        var out = ""
        var inBlock = false, inString = false
        var index = source.startIndex
        while index < source.endIndex {
            let rest = source[index...]
            if inBlock {
                if rest.hasPrefix("*/") { inBlock = false; index = source.index(index, offsetBy: 2) }
                else { index = source.index(after: index) }
                continue
            }
            if !inString, rest.hasPrefix("/*") {
                inBlock = true; index = source.index(index, offsetBy: 2); continue
            }
            if !inString, rest.hasPrefix("//") {
                while index < source.endIndex, source[index] != "\n" { index = source.index(after: index) }
                continue
            }
            if source[index] == "\"" { inString.toggle() }
            if source[index] == "\n" { inString = false }
            out.append(source[index])
            index = source.index(after: index)
        }
        return out
    }

    /// Returns every `@available(...)` / `#available(...)` annotation in `source`
    /// that names at least one platform-with-version pair. Comments are stripped
    /// first. Deprecation-shaped attributes (`@available(*, deprecated, renamed:)`)
    /// name no version and are skipped rather than mis-parsed.
    func annotations(in rawSource: String) -> [Annotation] {
        let source = strippingComments(rawSource)
        var found: [Annotation] = []
        for marker in ["@available(", "#available("] {
            var cursor = source.startIndex
            while let start = source.range(of: marker, range: cursor..<source.endIndex) {
                cursor = start.upperBound
                guard let close = source[start.upperBound...].firstIndex(of: ")") else { continue }
                let body = String(source[start.upperBound..<close])
                var platforms: [(String, Version)] = []
                for clause in body.split(separator: ",") {
                    let tokens = clause.split(whereSeparator: { $0 == " " || $0 == "\n" || $0 == "\t" })
                    guard tokens.count == 2,
                          Self.floors[String(tokens[0])] != nil,
                          let version = Version(parsing: String(tokens[1])) else { continue }
                    platforms.append((String(tokens[0]), version))
                }
                if !platforms.isEmpty {
                    found.append(Annotation(text: marker + body + ")", platforms: platforms))
                }
            }
        }
        return found
    }

    /// An annotation is dead when every platform it names is at or below its floor.
    func isDead(_ annotation: Annotation) -> Bool {
        annotation.platforms.allSatisfy { name, version in
            guard let floor = Self.floors[name] else { return false }
            return version <= floor
        }
    }

    // MARK: - Scanner self-checks (prove the detector can fail)

    func test_scanner_flagsAttributeBelowFloor() {
        let found = annotations(in: "@available(iOS 17.0, *)\nfunc thing() {}")
        XCTAssertEqual(found.count, 1)
        XCTAssertTrue(isDead(found[0]))
    }

    func test_scanner_flagsCheckExactlyAtFloor() {
        // iOS 18.0 == the floor, so the check is always true.
        let found = annotations(in: "if #available(iOS 18.0, *) { a() } else { b() }")
        XCTAssertEqual(found.count, 1)
        XCTAssertTrue(isDead(found[0]))
    }

    func test_scanner_allowsAnnotationLiveOnAnyPlatform() {
        // Dead for macOS (floor 26), live for iOS (floor 18) — must not be flagged.
        let found = annotations(in: "if #available(iOS 26.0, watchOS 26.0, macOS 26.0, *) { glass() }")
        XCTAssertEqual(found.count, 1)
        XCTAssertFalse(isDead(found[0]))
    }

    func test_EDGE_scanner_ignoresDeprecationAttributes() {
        XCTAssertTrue(annotations(in: "@available(*, deprecated, renamed: \"yourPodsFree\")").isEmpty)
    }

    func test_EDGE_scanner_ignoresAnnotationsInsideComments() {
        // The shape left behind at every cleanup site: prose naming the guard that
        // was removed. Reading it as code makes the guard fire on its own fix.
        let documented = """
        // These were `#available(iOS 18.0, *)` guards with an unchanged-self fallback.
        /// The old `@available(iOS 14.0, *)` attribute is gone.
        /* @available(iOS 16.2, *) */
        func accentedFullColor() -> some View { self }
        """
        XCTAssertTrue(annotations(in: documented).isEmpty)
    }

    func test_scanner_stillSeesCodeOnALineThatAlsoHasAComment() {
        // Stripping comments must not blind the scanner to real code beside one.
        let found = annotations(in: "@available(iOS 17.0, *) // legacy, remove me")
        XCTAssertEqual(found.count, 1)
        XCTAssertTrue(isDead(found[0]))
    }

    // MARK: - The floors must match project.yml

    func test_declaredFloorsMatchProjectYml() throws {
        let spec = try String(contentsOf: Self.repoRoot.appendingPathComponent("project.yml"),
                              encoding: .utf8)
        XCTAssertTrue(spec.contains("iOS: \"18.0\""),
                      "project.yml iOS floor moved — update DeploymentFloorGuardTests.floors to match")
        XCTAssertTrue(spec.contains("macOS: \"26.0\""),
                      "project.yml macOS floor moved — update DeploymentFloorGuardTests.floors to match")
        XCTAssertTrue(spec.contains("WATCHOS_DEPLOYMENT_TARGET: \"10.0\""),
                      "project.yml watchOS floor moved — update DeploymentFloorGuardTests.floors to match")
    }

    // MARK: - The repo itself

    func test_noAvailabilityAnnotationIsDeadAtTheDeploymentFloor() throws {
        var violations: [String] = []
        for (name, contents) in try sourceFiles() {
            for annotation in annotations(in: contents) where isDead(annotation) {
                let detail = annotation.platforms
                    .map { "\($0.name) \($0.version) <= floor \(Self.floors[$0.name]!)" }
                    .joined(separator: ", ")
                violations.append("\(name): \(annotation.text) — \(detail)")
            }
        }
        XCTAssertTrue(violations.isEmpty, """
            \(violations.count) availability annotation(s) can never be false at the \
            current deployment floors. Delete the guard and keep the guarded code; for \
            `#available`, the else-branch is dead and must go too:
            \(violations.joined(separator: "\n"))
            """)
    }

    // MARK: - Apple silicon only

    /// The Mac is Apple silicon only. One base setting, `ARCHS[sdk=macosx*]: arm64`, covers
    /// every macOS target, including ones added later; iOS and watchOS ignore it. Any other
    /// ARCHS-family setting is how a target slips back: a per-target `ARCHS`, even `arm64`,
    /// shadows the base, and a reset to `$(ARCHS_STANDARD)` builds x86_64 in Release.
    func test_archDetectors_flagEveryWayAMacTargetGetsX86_64_andAcceptTheShippedShape() {
        let ymlBase = "settings:\n  base:\n    SWIFT_VERSION: \"6.0\"\n    ARCHS[sdk=macosx*]: arm64\n"
        let pbxBase = "\t\t\t\t\"ARCHS[sdk=macosx*]\" = arm64;\n\t\t\t\t\"ARCHS[sdk=macosx*]\" = arm64;\n"
        let rows: [(name: String, yml: String?, pbx: String?, clean: Bool)] = [
            ("yml shipped shape", ymlBase, nil, true),
            ("yml base key quoted", "settings:\n  base:\n    \"ARCHS[sdk=macosx*]\": arm64\n", nil, true),
            ("yml base line missing", "settings:\n  base:\n    SWIFT_VERSION: \"6.0\"\n", nil, false),
            ("yml base allows x86_64", "settings:\n  base:\n    ARCHS[sdk=macosx*]: arm64 x86_64\n", nil, false),
            ("yml per-target ARCHS returns", ymlBase + "targets:\n  M:\n    settings:\n      base:\n        ARCHS: arm64\n", nil, false),
            ("yml per-target standard archs", ymlBase + "        ARCHS: $(ARCHS_STANDARD)\n", nil, false),
            ("yml VALID_ARCHS", ymlBase + "        VALID_ARCHS: arm64 x86_64\n", nil, false),
            ("yml commented-out line ignored", ymlBase + "        # ARCHS: x86_64\n", nil, true),
            ("pbx shipped shape", nil, pbxBase, true),
            ("pbx only one configuration", nil, "\t\t\t\t\"ARCHS[sdk=macosx*]\" = arm64;\n", false),
            ("pbx target reset to standard", nil, pbxBase + "\t\t\t\tARCHS = \"$(ARCHS_STANDARD)\";\n", false),
            ("pbx stale per-target arm64", nil, pbxBase + "\t\t\t\tARCHS = arm64;\n", false),
            ("pbx conditional with x86_64", nil, "\t\t\t\t\"ARCHS[sdk=macosx*]\" = \"arm64 x86_64\";\n" + pbxBase, false),
        ]
        for row in rows {
            let found = row.yml.map(Self.ymlArchViolations) ?? Self.pbxprojArchViolations(row.pbx ?? "")
            XCTAssertEqual(found.isEmpty, row.clean, "\(row.name): \(found)")
        }
    }

    func test_everyMacTargetBuildsArm64Only() throws {
        let yml = try String(contentsOf: Self.repoRoot.appendingPathComponent("project.yml"), encoding: .utf8)
        let pbx = try String(contentsOf: Self.repoRoot.appendingPathComponent("YourPods.xcodeproj/project.pbxproj"),
                             encoding: .utf8)
        let violations = Self.ymlArchViolations(yml) + Self.pbxprojArchViolations(pbx)
        XCTAssertTrue(violations.isEmpty, """
            The Mac must build arm64 only, from the one base setting. Fix project.yml, \
            then run xcodegen generate:
            \(violations.joined(separator: "\n"))
            """)
    }

    func test_noTargetReplacesTheProjectsCompilationConditions() throws {
        let pbx = try String(contentsOf: Self.repoRoot.appendingPathComponent("YourPods.xcodeproj/project.pbxproj"),
                             encoding: .utf8)
        let lines = pbx.components(separatedBy: "\n").map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { $0.hasPrefix("SWIFT_ACTIVE_COMPILATION_CONDITIONS = ") }
        XCTAssertTrue(lines.contains("SWIFT_ACTIVE_COMPILATION_CONDITIONS = DEBUG;"),
                      "precondition: the project's Debug condition")
        XCTAssertEqual(lines.filter { !$0.contains("DEBUG") && !$0.contains("$(inherited)") }, [],
                       "a target-level override without $(inherited) drops DEBUG from that target's Debug build")
    }

    func test_everyTargetShipsTheProjectsBuildNumber() throws {
        let pbx = try String(contentsOf: Self.repoRoot.appendingPathComponent("YourPods.xcodeproj/project.pbxproj"),
                             encoding: .utf8)
        let values = Set(pbx.components(separatedBy: "\n").map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { $0.hasPrefix("CURRENT_PROJECT_VERSION = ") }
            .map { String($0.dropFirst("CURRENT_PROJECT_VERSION = ".count).dropLast()) }
            .filter { $0 != "\"$(inherited)\"" })
        XCTAssertEqual(values.count, 1, "every bundle must carry the build number /done-yp bumps; found \(values.sorted())")
    }

    static func ymlArchViolations(_ text: String) -> [String] {
        var out: [String] = []
        var baseLines = 0
        for (index, raw) in text.components(separatedBy: "\n").enumerated() {
            let code = raw.components(separatedBy: "#").first ?? ""    // drop a YAML comment
            let key = code.trimmingCharacters(in: .whitespaces)
                .replacingOccurrences(of: "\"", with: "").replacingOccurrences(of: "'", with: "")
            guard key.hasPrefix("ARCHS") || key.hasPrefix("VALID_ARCHS") else { continue }
            let isBaseIndent = code.hasPrefix("    ") && !code.hasPrefix("     ")
            if isBaseIndent && key == "ARCHS[sdk=macosx*]: arm64" {
                baseLines += 1
            } else {
                out.append("project.yml:\(index + 1): `\(key)` — the only ARCHS setting allowed is the base `ARCHS[sdk=macosx*]: arm64`")
            }
        }
        if baseLines != 1 {
            out.append("project.yml: expected exactly one base `ARCHS[sdk=macosx*]: arm64`, found \(baseLines)")
        }
        return out
    }

    static func pbxprojArchViolations(_ text: String) -> [String] {
        var out: [String] = []
        var conditional = 0
        for (index, raw) in text.components(separatedBy: "\n").enumerated() {
            let line = raw.trimmingCharacters(in: .whitespaces)
            let key = (line.components(separatedBy: " = ").first ?? "").replacingOccurrences(of: "\"", with: "")
            guard key == "ARCHS" || key.hasPrefix("ARCHS[") || key.hasPrefix("VALID_ARCHS") else { continue }
            if line == "\"ARCHS[sdk=macosx*]\" = arm64;" {
                conditional += 1
            } else {
                out.append("project.pbxproj:\(index + 1): `\(line)` — only the base `ARCHS[sdk=macosx*] = arm64` is allowed")
            }
        }
        if conditional < 2 {
            out.append("project.pbxproj: expected the base `ARCHS[sdk=macosx*] = arm64` in the project's Debug and Release configurations, found \(conditional)")
        }
        return out
    }

    // MARK: - Sources

    private static var repoRoot: URL {
        // <repo>/YourPodsTests/DeploymentFloorGuardTests.swift → <repo>
        URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
    }

    private func sourceFiles() throws -> [(name: String, contents: String)] {
        let roots = ["YourPods/YourPods", "YourPodsWidgets", "YourPodsWatch",
                     "YourPodsComplication", "YourPodsTests", "YourPodsMenuBarKit"]
        var files: [(String, String)] = []
        for root in roots {
            let dir = Self.repoRoot.appendingPathComponent(root)
            guard let walker = FileManager.default.enumerator(at: dir,
                                                              includingPropertiesForKeys: nil) else {
                XCTFail("Could not enumerate \(dir.path) — scanner is misrooted, fix the path instead of skipping")
                continue
            }
            for case let url as URL in walker where url.pathExtension == "swift" {
                // This file's scanner self-checks hold deliberately-dead annotations as
                // string fixtures, and a text scanner cannot tell a fixture from real
                // code. Skip it here rather than weakening the fixtures — they are the
                // positive control that proves the detector can fail.
                guard url.lastPathComponent != "DeploymentFloorGuardTests.swift" else { continue }
                files.append((root + "/" + url.lastPathComponent,
                              try String(contentsOf: url, encoding: .utf8)))
            }
        }
        XCTAssertGreaterThan(files.count, 300,
                             "Only \(files.count) sources found — scanner is misrooted, fix the path instead of skipping")
        return files
    }
}
