import XCTest

/// Every target builds in Swift 6 language mode with complete checking
/// (since 26.10). The setting lives ONCE at the base of project.yml so a new target can't
/// start in mode 5; a per-target `SWIFT_VERSION` line is how a target slips back.
///
/// The detection is two pure functions over text (`ymlViolations`, `pbxprojViolations`).
/// The file-backed tests feed them the real files; one table-driven test feeds them
/// fixtures, so each way a target could slip back (flat shorthand, per-config
/// override, odd quoting, a build flag, a stale project.pbxproj) is pinned on its own.
final class SwiftLanguageModeGuardTests: XCTestCase {

    private enum Rule: String, Sendable {
        /// The base setting is missing, duplicated at the base level, or has the wrong value.
        case baseSetting
        /// A second `SWIFT_VERSION` / `SWIFT_STRICT_CONCURRENCY`: a target, flat or per-config override.
        case override
        /// `-swift-version`, `-strict-concurrency` or `-language-mode` in a build flag.
        case flag
        /// project.pbxproj disagrees with project.yml (a stale value, or no Swift setting at all).
        case pbxprojDrift
    }

    private struct Violation: Sendable {
        let line: Int
        let rule: Rule
        let reason: String
    }

    private var repoRoot: URL {
        URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
    }

    private var projectYml: String {
        get throws {
            try String(contentsOf: repoRoot.appendingPathComponent("project.yml"), encoding: .utf8)
        }
    }

    private var projectPbxproj: String {
        get throws {
            try String(contentsOf: repoRoot.appendingPathComponent("YourPods.xcodeproj/project.pbxproj"), encoding: .utf8)
        }
    }

    private func describe(_ violations: [Violation]) -> String {
        violations.map { "line \($0.line): \($0.reason)" }.joined(separator: "; ")
    }

    // MARK: - The real files

    func test_baseSettingsAreSwift6WithCompleteChecking() throws {
        let violations = Self.ymlViolations(try projectYml).filter { $0.rule == .baseSetting }
        XCTAssertTrue(violations.isEmpty,
                      "project.yml base settings must say SWIFT_VERSION: \"6.0\" and SWIFT_STRICT_CONCURRENCY: complete — \(describe(violations))")
    }

    func test_noTargetOverridesTheLanguageMode() throws {
        let violations = Self.ymlViolations(try projectYml).filter { $0.rule == .override }
        XCTAssertTrue(violations.isEmpty,
                      "Per-target or per-config override — delete it; the base setting governs every target: \(describe(violations))")
    }

    func test_noTargetedOrMinimalCheckingAnywhere() throws {
        let yml = try projectYml
        let violations = Self.ymlViolations(yml).filter { $0.rule == .flag }
        XCTAssertTrue(violations.isEmpty, "A build flag sets the language mode or the checking level: \(describe(violations))")
        XCTAssertFalse(yml.contains("SWIFT_STRICT_CONCURRENCY: targeted"))
        XCTAssertFalse(yml.contains("SWIFT_STRICT_CONCURRENCY: minimal"))
    }

    /// project.pbxproj is committed and is what Xcode builds. A bad conflict resolution when
    /// `main` (still 5.10 / targeted) is merged in, or a hand edit in Xcode, can leave it
    /// disagreeing with project.yml while every project.yml check stays green.
    func test_projectPbxprojAgreesWithProjectYml() throws {
        let violations = Self.pbxprojViolations(try projectPbxproj)
        XCTAssertTrue(violations.isEmpty,
                      "project.pbxproj must say SWIFT_VERSION = 6.0 and SWIFT_STRICT_CONCURRENCY = complete everywhere — run xcodegen generate: \(describe(violations))")
    }

    // MARK: - The detectors, on fixtures

    private struct Row: Sendable {
        enum Source: Sendable { case yml, pbxproj }
        let name: String
        let source: Source
        let text: String
        /// Rules the detector must report. Empty means the text is clean and must report nothing.
        let expect: Set<Rule>
    }

    private static let header = ["settings:", "  base:", "    SWIFT_VERSION: \"6.0\"", "    SWIFT_STRICT_CONCURRENCY: complete"]
    private static let targetSettings = ["targets:", "  YourPods:", "    settings:", "      base:"]

    private static func ymlRow(_ name: String, _ lines: [String], _ expect: Set<Rule>) -> Row {
        Row(name: name, source: .yml, text: lines.joined(separator: "\n"), expect: expect)
    }

    private static func pbxRow(_ name: String, _ lines: [String], _ expect: Set<Rule>) -> Row {
        Row(name: name, source: .pbxproj, text: lines.joined(separator: "\n"), expect: expect)
    }

    private static let goodPbx = ["\t\t\t\tSWIFT_STRICT_CONCURRENCY = complete;", "\t\t\t\tSWIFT_VERSION = 6.0;"]

    private static let rows: [Row] = [
        // Clean shapes: nothing may be reported.
        ymlRow("shipped shape", header + targetSettings + ["        PRODUCT_BUNDLE_IDENTIFIER: x"], []),
        ymlRow("comments naming the old values",
               header + ["    # was SWIFT_VERSION: \"5.10\" / SWIFT_STRICT_CONCURRENCY: targeted", "    FOO: bar # SWIFT_VERSION: 5"], []),
        ymlRow("base values quoted, padded and commented",
               ["settings:", "  base:", "    SWIFT_VERSION:   '6.0'  # six", "    \"SWIFT_STRICT_CONCURRENCY\":  \"complete\""], []),
        pbxRow("shipped shape", ["buildSettings = {"] + goodPbx + ["};", "buildSettings = {"] + goodPbx
               + ["OTHER_SWIFT_FLAGS = (", "\"$(inherited)\",", "\"-enable-upcoming-feature\",", "SomeFeature,", ");", "};"], []),
        pbxRow("quoted values", ["SWIFT_STRICT_CONCURRENCY = \"complete\";", "SWIFT_VERSION = \"6.0\";"], []),

        // project.yml: the ways a target slips back.
        ymlRow("base reverted to 5.10 and targeted",
               ["settings:", "  base:", "    SWIFT_VERSION: \"5.10\"", "    SWIFT_STRICT_CONCURRENCY: targeted"], [.baseSetting]),
        ymlRow("base line deleted, only a target sets it",
               ["settings:", "  base:", "    FOO: bar"] + targetSettings
               + ["        SWIFT_VERSION: \"6.0\"", "        SWIFT_STRICT_CONCURRENCY: complete"], [.baseSetting, .override]),
        ymlRow("per-target override under base (8 spaces)", header + targetSettings + ["        SWIFT_VERSION: \"5.10\""], [.override]),
        ymlRow("flat per-target shorthand (6 spaces)",
               header + ["targets:", "  YourPods:", "    settings:", "      SWIFT_VERSION: \"5.10\""], [.override]),
        ymlRow("per-config override", header + ["  configs:", "    Debug:", "      SWIFT_VERSION: \"5.10\""], [.override]),
        ymlRow("quoted and padded targeted override",
               header + targetSettings + ["        SWIFT_STRICT_CONCURRENCY :   \"targeted\""], [.override]),
        ymlRow("conditional key", header + targetSettings + ["        \"SWIFT_VERSION[sdk=macosx*]\": \"5.10\""], [.override]),
        ymlRow("-swift-version flag", header + ["    OTHER_SWIFT_FLAGS:", "      - \"-swift-version\"", "      - \"5\""], [.flag]),
        ymlRow("-strict-concurrency flag", header + ["    OTHER_SWIFT_FLAGS:", "      - \"-strict-concurrency=minimal\""], [.flag]),
        ymlRow("-language-mode flag", header + ["    OTHER_SWIFT_FLAGS:", "      - \"-language-mode\"", "      - \"5\""], [.flag]),
        // Runtime isolation checks stay on in Release by design, so this flag is forbidden too.
        ymlRow("-disable-dynamic-actor-isolation flag",
               header + ["    OTHER_SWIFT_FLAGS:", "      - \"-disable-dynamic-actor-isolation\""], [.flag]),

        // project.pbxproj: it can drift from project.yml.
        pbxRow("SWIFT_VERSION drifted to 5.10 in one block", goodPbx + ["SWIFT_VERSION = 5.10;"], [.pbxprojDrift]),
        pbxRow("checking drifted to targeted", ["SWIFT_STRICT_CONCURRENCY = targeted;", "SWIFT_VERSION = 6.0;"], [.pbxprojDrift]),
        pbxRow("quoted minimal", ["SWIFT_STRICT_CONCURRENCY = \"minimal\";", "SWIFT_VERSION = 6.0;"], [.pbxprojDrift]),
        pbxRow("conditional key", goodPbx + ["\"SWIFT_VERSION[sdk=macosx*]\" = 5.0;"], [.pbxprojDrift]),
        pbxRow("no Swift setting at all", ["buildSettings = {", "};"], [.pbxprojDrift]),
        pbxRow("OTHER_SWIFT_FLAGS list carries -swift-version",
               goodPbx + ["OTHER_SWIFT_FLAGS = (", "\"$(inherited)\",", "\"-swift-version\",", "5,", ");"], [.flag]),
        pbxRow("OTHER_SWIFT_FLAGS single value carries -strict-concurrency",
               goodPbx + ["OTHER_SWIFT_FLAGS = \"-strict-concurrency=minimal\";"], [.flag]),
        pbxRow("OTHER_SWIFT_FLAGS list carries -disable-dynamic-actor-isolation",
               goodPbx + ["OTHER_SWIFT_FLAGS = (", "\"$(inherited)\",", "\"-disable-dynamic-actor-isolation\",", ");"], [.flag]),
    ]

    func test_detectors_flagEveryWayBackToMode5_andAcceptTheShippedShape() {
        for row in Self.rows {
            let found = row.source == .yml ? Self.ymlViolations(row.text) : Self.pbxprojViolations(row.text)
            let rules = Set(found.map(\.rule))
            if row.expect.isEmpty {
                XCTAssertTrue(found.isEmpty, "\(row.source) \"\(row.name)\" is clean but reported: \(describe(found))")
            } else {
                XCTAssertTrue(row.expect.isSubset(of: rules),
                              "\(row.source) \"\(row.name)\" must report \(row.expect) but reported \(rules): \(describe(found))")
            }
        }
    }

    // MARK: - Detectors

    private static let required: [(key: String, value: String)] = [
        ("SWIFT_VERSION", "6.0"), ("SWIFT_STRICT_CONCURRENCY", "complete"),
    ]
    private static let forbiddenFlags = ["-swift-version", "-strict-concurrency", "-language-mode", "-disable-dynamic-actor-isolation"]

    /// `text` without surrounding whitespace and one pair of matching quotes.
    private static func unquoted(_ text: String) -> String {
        var value = text.trimmingCharacters(in: .whitespaces)
        if value.count >= 2, let first = value.first, first == "\"" || first == "'", value.last == first {
            value = String(value.dropFirst().dropLast())
        }
        return value.trimmingCharacters(in: .whitespaces)
    }

    /// A YAML line without its comment: empty for a comment line, cut at the first ` #` otherwise.
    private static func yamlCode(_ line: String) -> String {
        if line.trimmingCharacters(in: .whitespaces).hasPrefix("#") { return "" }
        if let comment = line.range(of: " #") { return String(line[..<comment.lowerBound]) }
        return line
    }

    /// project.yml is clean when each key appears exactly once, as the 4-space base line with
    /// the required value, and no build flag sets the mode or the checking level. Counting every
    /// occurrence (not just one indentation) is what catches flat shorthand and `configs:`.
    private static func ymlViolations(_ text: String) -> [Violation] {
        var out: [Violation] = []
        var occurrences: [String: [(line: Int, isBase: Bool, value: String)]] = [:]
        for (index, raw) in text.components(separatedBy: "\n").enumerated() {
            let code = yamlCode(raw)
            let trimmed = code.trimmingCharacters(in: .whitespaces)
            guard !trimmed.isEmpty else { continue }
            let number = index + 1
            for flag in forbiddenFlags where trimmed.contains(flag) {
                out.append(Violation(line: number, rule: .flag, reason: "`\(flag)` in a build flag: \(trimmed)"))
            }
            for (key, _) in required where trimmed.contains(key) {
                let parts = trimmed.split(separator: ":", maxSplits: 1, omittingEmptySubsequences: false)
                let name = unquoted(String(parts[0]))
                let value = parts.count == 2 ? unquoted(String(parts[1])) : ""
                let indent = code.prefix { $0 == " " }.count
                occurrences[key, default: []].append((number, name == key && indent == 4, value))
            }
        }
        for (key, want) in required {
            let found = occurrences[key] ?? []
            let base = found.filter(\.isBase)
            if base.count != 1 {
                out.append(Violation(line: 0, rule: .baseSetting,
                                     reason: "expected exactly one 4-space base `\(key)` line, found \(base.count)"))
            } else if base[0].value != want {
                out.append(Violation(line: base[0].line, rule: .baseSetting,
                                     reason: "base `\(key)` is `\(base[0].value)`, must be `\(want)`"))
            }
            for extra in found where !(extra.isBase && base.count == 1) {
                out.append(Violation(line: extra.line, rule: .override,
                                     reason: "`\(key)` set outside the base line (value `\(extra.value)`)"))
            }
        }
        return out.sorted { $0.line < $1.line }
    }

    /// project.pbxproj is clean when every `SWIFT_VERSION` is 6.0 and every
    /// `SWIFT_STRICT_CONCURRENCY` is complete (at least one of each, so an empty file can't pass),
    /// and no `OTHER_SWIFT_FLAGS` value carries a mode or checking flag.
    private static func pbxprojViolations(_ text: String) -> [Violation] {
        var out: [Violation] = []
        var seen: [String: Int] = [:]
        var inFlags = false
        for (index, raw) in text.components(separatedBy: "\n").enumerated() {
            let number = index + 1
            let trimmed = raw.trimmingCharacters(in: .whitespaces)
            // Split on " = " (not "="): a conditional key like "SWIFT_VERSION[sdk=macosx*]" holds one.
            let assignment = trimmed.range(of: " = ")
            let name = assignment.map { unquoted(String(trimmed[..<$0.lowerBound])) } ?? ""
            var value = assignment.map { String(trimmed[$0.upperBound...]).trimmingCharacters(in: .whitespaces) } ?? ""
            if value.hasSuffix(";") { value.removeLast() }
            value = unquoted(value)
            for (key, want) in required where name == key || name.hasPrefix(key + "[") {
                seen[key, default: 0] += 1
                if value != want {
                    out.append(Violation(line: number, rule: .pbxprojDrift, reason: "`\(name) = \(value)`, must be `\(want)`"))
                }
            }
            if name.hasPrefix("OTHER_SWIFT_FLAGS") { inFlags = true }
            if inFlags {
                for flag in forbiddenFlags where trimmed.contains(flag) {
                    out.append(Violation(line: number, rule: .flag, reason: "`\(flag)` in OTHER_SWIFT_FLAGS: \(trimmed)"))
                }
                if trimmed.hasSuffix(";") { inFlags = false }
            }
        }
        for (key, _) in required where seen[key, default: 0] == 0 {
            out.append(Violation(line: 0, rule: .pbxprojDrift, reason: "no `\(key)` setting found"))
        }
        return out.sorted { $0.line < $1.line }
    }
}
