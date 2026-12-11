import XCTest

/// Movement lives in `Utils/MotionPreference.swift`, on every platform.
/// This fails on the three shapes that move regardless: a `.transition` with `.move` or `.scale`, a
/// `.symbolEffect(.pulse)` with no `isActive:` switch, and `scrollTo` inside `withAnimation`.
///
/// What is deliberately not banned: plain fades and small state animations, 27 harmless
/// `withAnimation` lines. The helper file is exempt from the scroll rule only (it is where the
/// animated `scrollTo` lives); a raw transition or pulse there is still flagged, and a fixture row
/// proves it.
///
/// `test_displayPreferences_applyOnBothPlatforms` counts each named display-preference call site in
/// the macOS and iOS projections of its file. Increase Contrast applies on both platforms: the
/// `ContrastPreference` expression appears once in each, and the pre-parity iOS fallback in neither.
/// Reduce Motion likewise: the helper's `MotionPreference` adapters, with no raw iOS fallback. A
/// note's colour is drawn and spoken on both platforms too.
final class MotionGuardTests: XCTestCase {

    static let roots = ["YourPods/YourPods"]
    static let helperPath = "YourPods/YourPods/Utils/MotionPreference.swift"

    /// `file:line: rule` for every offending shape, in any platform arm.
    static func violations(in source: String, file: String) -> [String] {
        let text = SourceScanning.masked(source)
        var found: [String] = []

        for index in SourceScanning.indices(of: ".transition(", in: text) {
            let open = index + ".transition".count
            guard let close = SourceScanning.matching(text, open: open) else { continue }
            let argument = String(text[(open + 1)..<close])
            if argument.range(of: #"\.(move|scale)\b"#, options: .regularExpression) != nil {
                found.append("\(file):\(SourceScanning.line(of: index, in: text)): .transition with movement")
            }
        }

        for index in SourceScanning.indices(of: ".symbolEffect(", in: text) {
            let open = index + ".symbolEffect".count
            guard let close = SourceScanning.matching(text, open: open) else { continue }
            let arguments = topLevelArguments(in: Array(text[(open + 1)..<close]))
            let first = arguments.first.map { String($0).trimmingCharacters(in: .whitespacesAndNewlines) }
            let hasTopLevelSwitch = arguments.dropFirst().contains {
                String($0).range(of: #"^\s*isActive\s*:"#, options: .regularExpression) != nil
            }
            if first == ".pulse", !hasTopLevelSwitch {
                found.append("\(file):\(SourceScanning.line(of: index, in: text)): .symbolEffect(.pulse) with no off switch")
            }
        }

        if file != helperPath {
            for index in SourceScanning.indices(of: "withAnimation", in: text) {
                var k = SourceScanning.skipSpaces(text, index + "withAnimation".count)
                if k < text.count, text[k] == "(", let close = SourceScanning.matching(text, open: k) {
                    k = SourceScanning.skipSpaces(text, close + 1)
                }
                if k < text.count, text[k] == "{", let close = SourceScanning.matching(text, open: k),
                   String(text[k...close]).contains("scrollTo(") {
                    found.append("\(file):\(SourceScanning.line(of: index, in: text)): animated scrollTo")
                }
            }
        }
        return found
    }

    private static func topLevelArguments(in text: [Character]) -> [[Character]] {
        var arguments: [[Character]] = []
        var start = 0
        var depths = (parentheses: 0, brackets: 0, braces: 0)
        for index in text.indices {
            switch text[index] {
            case "(": depths.parentheses += 1
            case ")": depths.parentheses -= 1
            case "[": depths.brackets += 1
            case "]": depths.brackets -= 1
            case "{": depths.braces += 1
            case "}": depths.braces -= 1
            case "," where depths.parentheses == 0 && depths.brackets == 0 && depths.braces == 0:
                arguments.append(Array(text[start..<index]))
                start = index + 1
            default: break
            }
        }
        arguments.append(Array(text[start..<text.count]))
        return arguments
    }

    func test_scanner_classifiesTheFixtureRows() {
        let helper = Self.helperPath
        let rows: [(why: String, source: String, file: String, expected: Int)] = [
            ("a slide", ".transition(.move(edge: .top))", "F.swift", 1),
            ("a slide combined with a fade", ".transition(.move(edge: .bottom).combined(with: .opacity))", "F.swift", 1),
            ("a scale combined with a fade", ".transition(.opacity.combined(with: .scale(scale: 0.9)))", "F.swift", 1),
            ("an asymmetric slide", ".transition(.asymmetric(insertion: .move(edge: .top), removal: .opacity))", "F.swift", 1),
            ("a bare scale", ".transition(.scale.combined(with: .opacity))", "F.swift", 1),
            ("a wrapped transition", ".transition(\n    .move(edge: .top)\n)", "F.swift", 1),
            ("a plain fade", ".transition(.opacity)", "F.swift", 0),
            ("the helper modifier", ".motionTransition(.move(edge: .top))", "F.swift", 0),
            ("a pulse with no off switch", ".symbolEffect(.pulse)", "F.swift", 1),
            ("a pulse with one", ".symbolEffect(.pulse, isActive: ok)", "F.swift", 0),
            ("a repeating pulse without a switch", ".symbolEffect(.pulse, options: .repeating)", "F.swift", 1),
            ("a default-options pulse without a switch", ".symbolEffect(.pulse, options: .default)", "F.swift", 1),
            ("a multiline pulse with options and no switch", ".symbolEffect(\n    .pulse,\n    options: .repeating\n)", "F.swift", 1),
            ("a modified pulse with a top-level switch", ".symbolEffect(.pulse, options: .repeating, isActive: ok)", "F.swift", 0),
            ("a nested isActive does not switch off the pulse", ".symbolEffect(.pulse, options: pulseOptions(isActive: true))", "F.swift", 1),
            ("a one-shot bounce", ".symbolEffect(.bounce, value: done)", "F.swift", 0),
            ("an animated scroll", "withAnimation(.easeInOut(duration: 0.3)) { proxy.scrollTo(id, anchor: .center) }", "F.swift", 1),
            ("an animated scroll with a trailing closure only", "withAnimation { proxy.scrollTo(id) }", "F.swift", 1),
            ("a state animation", "withAnimation { flag.toggle() }", "F.swift", 0),
            ("a plain scroll", "proxy.scrollTo(id, anchor: .center)", "F.swift", 0),
            ("the animated scroll inside the helper", "withAnimation(animation) { scrollTo(id, anchor: anchor) }", helper, 0),
            ("a raw transition inside the helper is still flagged", ".transition(.move(edge: .top))", helper, 1),
            ("an unguarded pulse inside the helper is flagged", ".symbolEffect(.pulse)", helper, 1),
            ("a raw pulse in the helper's iOS arm is now flagged", "#if os(macOS)\ncontent.symbolEffect(.pulse, isActive: ok)\n#else\ncontent.symbolEffect(.pulse)\n#endif", helper, 1),
            ("a gated raw Mac transition is still flagged", "#if os(macOS)\n.transition(.move(edge: .top))\n#else\n.transition(.opacity)\n#endif", helper, 1),
            ("a comment", "// .transition(.move(edge: .top)) was the old shape", "F.swift", 0),
            ("movement in an iOS-only arm is now flagged", "#if os(iOS)\n.transition(.move(edge: .top))\n#endif", "F.swift", 1),
        ]
        for row in rows {
            XCTAssertEqual(Self.violations(in: row.source, file: row.file).count, row.expected, row.why)
        }
    }

    func test_noMovementOutsideTheHelper() throws {
        let files = try SourceScanning.swiftSources(under: Self.roots)
        XCTAssertGreaterThanOrEqual(files.count, 200, "YourPods/YourPods resolved to \(files.count) files — the root moved, the guard is blind")
        let found = files.flatMap { Self.violations(in: $0.text, file: $0.path) }
        XCTAssertEqual(found, [], """
            Movement that Reduce Motion must be able to turn off. Use .motionTransition(…), \
            .motionPulse() or proxy.scrollTo(_:anchor:reduceMotion:) from Utils/MotionPreference.swift.
            """)
    }

    /// Counts source expressions in each platform projection, without testing resolver values.
    private struct BoundaryRequirement {
        let snippet: String
        let mac: Int
        let ios: Int
    }

    private static func boundaryViolations(in source: String, file: String,
                                           requirements: [BoundaryRequirement]) -> [String] {
        let mac = compact(platformProjection(source, macOS: true))
        let ios = compact(platformProjection(source, macOS: false))
        return requirements.flatMap { requirement -> [String] in
            let snippet = compact(String(SourceScanning.masked(requirement.snippet, keepStrings: true)))
            let macCount = SourceScanning.indices(of: snippet, in: Array(mac)).count
            let iosCount = SourceScanning.indices(of: snippet, in: Array(ios)).count
            guard macCount != requirement.mac || iosCount != requirement.ios else { return [] }
            return ["\(file): expected Mac/iOS \(requirement.mac)/\(requirement.ios), found \(macCount)/\(iosCount): \(requirement.snippet)"]
        }
    }

    /// A private projection of the named `#if os(macOS)` / `#else` sites. Other conditions
    /// retain both arms; this guard deliberately makes no new general preprocessing contract.
    private static func platformProjection(_ source: String, macOS: Bool) -> String {
        struct Frame { let isMacCondition: Bool; var inElse = false }
        var stack: [Frame] = []
        var kept: [String] = []
        for line in String(SourceScanning.masked(source, keepStrings: true)).components(separatedBy: "\n") {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed.hasPrefix("#if ") {
                let condition = trimmed.dropFirst(4).replacingOccurrences(of: " ", with: "")
                stack.append(Frame(isMacCondition: condition == "os(macOS)"))
            } else if trimmed.hasPrefix("#else"), !stack.isEmpty {
                stack[stack.count - 1].inElse = true
            } else if trimmed.hasPrefix("#endif"), !stack.isEmpty {
                stack.removeLast()
            } else {
                let dropped = stack.contains { $0.isMacCondition && ($0.inElse == macOS) }
                if !dropped { kept.append(line) }
            }
        }
        return kept.joined(separator: "\n")
    }

    private static func compact(_ source: String) -> String {
        String(source.filter { !$0.isWhitespace })
    }

    /// The same expression on both platforms, and the pre-parity fallback gone from both.
    /// The retired text is banned from the whole file, so a later legitimate use of it there fails here by design.
    private static func sharedStyle(_ shared: String, retired: String) -> [BoundaryRequirement] {
        [BoundaryRequirement(snippet: shared, mac: 1, ios: 1),
         BoundaryRequirement(snippet: retired, mac: 0, ios: 0)]
    }

    func test_boundaryScanner_classifiesTheFixtureRows() {
        let transition = Self.sharedStyle(
            "content.transition(MotionPreference.transition(full, reduceMotion: reduceMotion))",
            retired: "content.transition(full)")
        let pulse = Self.sharedStyle(
            "content.symbolEffect(.pulse, isActive: MotionPreference.allowsLoopingEffects(reduceMotion: reduceMotion))",
            retired: "content.symbolEffect(.pulse)")
        let scroll = Self.sharedStyle(
            "MotionPreference.animation(.easeInOut(duration: 0.3), reduceMotion: reduceMotion)",
            retired: "withAnimation(.easeInOut(duration: 0.3)) { scrollTo(id, anchor: anchor) }")
        let noteValue = [BoundaryRequirement(snippet: Self.noteRowValue, mac: 1, ios: 1)]
        let note = [BoundaryRequirement(snippet: "Text(colorName(of: annotation))", mac: 1, ios: 1)]
        let contrast = Self.sharedStyle(
            ".foregroundStyle(.white.opacity(ContrastPreference.textOpacity(0.8, contrast: contrast)))",
            retired: ".foregroundStyle(.white.opacity(0.8))")
        let rows: [(why: String, source: String, rules: [BoundaryRequirement], accepted: Bool)] = [
            ("transition on both platforms", "content.transition(MotionPreference.transition(full, reduceMotion: reduceMotion))", transition, true),
            ("transition still gated to the Mac", "#if os(macOS)\ncontent.transition(MotionPreference.transition(full, reduceMotion: reduceMotion))\n#else\ncontent.transition(full)\n#endif", transition, false),
            ("pulse on both platforms", "content.symbolEffect(.pulse, isActive: MotionPreference.allowsLoopingEffects(reduceMotion: reduceMotion))", pulse, true),
            ("pulse still gated to the Mac", "#if os(macOS)\ncontent.symbolEffect(.pulse, isActive: MotionPreference.allowsLoopingEffects(reduceMotion: reduceMotion))\n#else\ncontent.symbolEffect(.pulse)\n#endif", pulse, false),
            ("scroll on both platforms", "MotionPreference.animation(.easeInOut(duration: 0.3), reduceMotion: reduceMotion)", scroll, true),
            ("scroll still gated to the Mac", "#if os(macOS)\nMotionPreference.animation(.easeInOut(duration: 0.3), reduceMotion: reduceMotion)\n#else\nwithAnimation(.easeInOut(duration: 0.3)) { scrollTo(id, anchor: anchor) }\n#endif", scroll, false),
            ("note colour text on both platforms", "Text(colorName(of: annotation))", note, true),
            ("note colour text still gated to the Mac", "#if os(macOS)\nText(colorName(of: annotation))\n#endif", note, false),
            ("note row value on both platforms", Self.noteRowValue, noteValue, true),
            ("note row value gated to the Mac", "#if os(macOS)\n" + Self.noteRowValue + "\n#endif", noteValue, false),
            ("contrast on both platforms", ".foregroundStyle(.white.opacity(ContrastPreference.textOpacity(0.8, contrast: contrast)))", contrast, true),
            ("contrast still gated to the Mac", "#if os(macOS)\n.foregroundStyle(.white.opacity(ContrastPreference.textOpacity(0.8, contrast: contrast)))\n#else\n.foregroundStyle(.white.opacity(0.8))\n#endif", contrast, false),
        ]
        for row in rows {
            XCTAssertEqual(Self.boundaryViolations(in: row.source, file: "Fixture.swift", requirements: row.rules).isEmpty,
                           row.accepted, row.why)
        }
    }

    func test_displayPreferences_applyOnBothPlatforms() throws {
        let files = try SourceScanning.swiftSources(under: Self.roots)
        let sourceByPath = Dictionary(uniqueKeysWithValues: files.map { ($0.path, $0.text) })
        var found: [String] = []
        for (file, rules) in Self.boundaryRequirements.sorted(by: { $0.key < $1.key }) {
            let source = try XCTUnwrap(sourceByPath[file], "Missing named display-preference site: \(file)")
            found += Self.boundaryViolations(in: source, file: file, requirements: rules)
        }
        XCTAssertEqual(found, [], "Display preferences apply on both platforms: no #if os(macOS) around a ContrastPreference or MotionPreference call site.")
    }

    /// The note row's VoiceOver value: its colour, then its sync state.
    private static let noteRowValue = ".accessibilityValue(NotesRowAccessibility.value(colorName: spokenColorName(of: annotation), isDirty: annotation.isDirty, isLimitParked: isLimitParked))"

    private static var boundaryRequirements: [String: [BoundaryRequirement]] {
        let views = "YourPods/YourPods/Views/"
        let environment = BoundaryRequirement(snippet: "@Environment(\\.colorSchemeContrast) private var contrast", mac: 1, ios: 1)
        func movement(_ snippet: String, count: Int = 1) -> BoundaryRequirement {
            BoundaryRequirement(snippet: snippet, mac: count, ios: count)
        }
        return [
            helperPath: [
                BoundaryRequirement(snippet: "@Environment(\\.accessibilityReduceMotion) private var reduceMotion", mac: 2, ios: 2),
            ] + sharedStyle("content.transition(MotionPreference.transition(full, reduceMotion: reduceMotion))", retired: "content.transition(full)")
              + sharedStyle("content.symbolEffect(.pulse, isActive: MotionPreference.allowsLoopingEffects(reduceMotion: reduceMotion))", retired: "content.symbolEffect(.pulse)")
              + sharedStyle("MotionPreference.animation(.easeInOut(duration: 0.3), reduceMotion: reduceMotion)", retired: "withAnimation(.easeInOut(duration: 0.3)) { scrollTo(id, anchor: anchor) }"),
            views + "Components/NowPlayingBar.swift": [movement(".motionPulse()")],
            views + "PlayerView.swift": [movement(".motionPulse()")],
            views + "Components/OfflineBanner.swift": [environment,
                movement(".motionTransition(.asymmetric(insertion: .move(edge: .top).combined(with: .opacity), removal: .move(edge: .top).combined(with: .opacity)))", count: 2)]
                + sharedStyle(".foregroundStyle(.white.opacity(ContrastPreference.textOpacity(0.8, contrast: contrast)))", retired: ".foregroundStyle(.white.opacity(0.8))"),
            views + "ContentView.swift": [movement(".motionTransition(.move(edge: .bottom))")],
            views + "HomeView.swift": [environment, movement(".motionTransition(.move(edge: .top).combined(with: .opacity))")]
                + sharedStyle(".foregroundStyle(.white.opacity(ContrastPreference.textOpacity(0.9, contrast: contrast)))", retired: ".foregroundStyle(.white.opacity(0.9))")
                + sharedStyle(".foregroundStyle(.white.opacity(ContrastPreference.textOpacity(0.8, contrast: contrast)))", retired: ".foregroundStyle(.white.opacity(0.8))"),
            views + "EpisodeRow.swift": [environment]
                + sharedStyle(".foregroundStyle(ContrastPreference.chipText(type == \"trailer\" ? .orange : .purple, contrast: contrast))", retired: ".foregroundStyle(type == \"trailer\" ? .orange : .purple)")
                + sharedStyle(".foregroundStyle(ContrastPreference.chipText(.red, contrast: contrast))", retired: ".foregroundStyle(.red)")
                + sharedStyle(".foregroundStyle(ContrastPreference.chipText(Color.accentColor, contrast: contrast))", retired: ".foregroundStyle(Color.accentColor)"),
            views + "LibraryView.swift": [
                BoundaryRequirement(snippet: environment.snippet, mac: 2, ios: 2),
                movement(".motionTransition(.opacity.combined(with: .scale(scale: 0.8)))"),
                movement(".motionTransition(.move(edge: .bottom).combined(with: .opacity))")]
                + sharedStyle(".foregroundColor(searchDescriptions ? ContrastPreference.chipText(.orange, contrast: contrast) : .primary)", retired: ".foregroundColor(searchDescriptions ? .orange : .primary)")
                + sharedStyle(".foregroundStyle(ContrastPreference.chipText(.red, contrast: contrast))", retired: ".foregroundStyle(.red)"),
            views + "NotesView.swift": [environment,
                movement(".motionTransition(.move(edge: .bottom).combined(with: .opacity))"),
                BoundaryRequirement(snippet: "@Environment(\\.accessibilityDifferentiateWithoutColor) private var differentiateWithoutColor", mac: 1, ios: 1),
                BoundaryRequirement(snippet: "Text(colorName(of: annotation))", mac: 1, ios: 1),
                BoundaryRequirement(snippet: noteRowValue, mac: 1, ios: 1)]
                // A note whose colour is the empty string (another client can send one) draws no blank caption.
                + sharedStyle("if differentiateWithoutColor, !colorName(of: annotation).isEmpty",
                              retired: "if differentiateWithoutColor, annotation.color != nil")
                + sharedStyle("private func spokenColorName(of annotation: Annotation) -> String {\nreturn colorName(of: annotation)\n}",
                              retired: "private func spokenColorName(of annotation: Annotation) -> String {\nreturn \"\"\n}")
                + sharedStyle(".foregroundColor(selectedTag == tag ? ContrastPreference.chipText(.accentColor, contrast: contrast) : .primary)", retired: ".foregroundColor(selectedTag == tag ? .accentColor : .primary)"),
            views + "PodcastSearchView.swift": [movement(".motionTransition(.scale.combined(with: .opacity))")],
            "YourPods/YourPods/YourPodsApp.swift": [movement(".motionTransition(.opacity.combined(with: .scale(scale: 0.9)))")],
            views + "Components/TranscriptListSheet.swift": [
                BoundaryRequirement(snippet: "@Environment(\\.accessibilityReduceMotion) private var reduceMotion", mac: 1, ios: 1),
                BoundaryRequirement(snippet: "private var reduceMotion: Bool { false }", mac: 0, ios: 0),
                movement("proxy.scrollTo(visibleTranscript.items[newIndex].id, anchor: .center, reduceMotion: reduceMotion)"),
                movement("proxy.scrollTo(transcript.items[itemIndex].id, anchor: .center, reduceMotion: reduceMotion)"),
                movement("proxy.scrollTo(visibleTranscript.items[currentIndex].id, anchor: .center)")],
        ]
    }
}
