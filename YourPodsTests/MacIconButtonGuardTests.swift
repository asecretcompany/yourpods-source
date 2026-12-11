import XCTest

/// Every control the Mac window draws as a bare symbol has a name for VoiceOver and Voice Control
/// (`.accessibilityLabel`) and a Mac-only tooltip for the pointer (`.macTooltip` or Mac-scoped `.help`).
///
/// Why a second guard beside `ToolbarAccessibilityGuardTests`: that one reads only the `label: {`
/// closures of `ToolbarItem` blocks, and says an icon-only button in a view body is out of its
/// scope. Most unnamed icon buttons are in bodies: the episode detail transport, the search clear
/// button, a row's download button and ellipsis menu. This guard reads every `Button`, `Menu`,
/// `NavigationLink`, `Link` and `Toggle` in the views the Mac window renders.
///
/// What it reads: source text, comments and string literals blanked, the `#if os(iOS)` arms the Mac
/// never compiles dropped. What it cannot see: a name or tooltip applied by a parent container looks
/// absent; a custom wrapper control is invisible; `.labelsHidden()` toggles and picker segments are
/// not handled (code map traps 4 and 5).
final class MacIconButtonGuardTests: XCTestCase {

    static let roots = ["YourPods/YourPods/Views", "YourPods/YourPods/Mac"]
    static let controlKinds = ["Button", "Menu", "NavigationLink", "Link", "Toggle"]

    /// A view a label may draw besides its symbol without carrying text.
    static let silentViews: Set<String> = [
        "Image", "ProgressView", "Circle", "RoundedRectangle", "Rectangle", "Capsule", "Ellipse",
        "ZStack", "HStack", "VStack", "Color", "Spacer", "EmptyView", "Group", "ForEach", "Divider",
    ]
    static let notCalls: Set<String> = ["if", "while", "switch", "guard", "return", "case", "let", "var", "in", "where", "else", "for"]

    struct Control: Equatable {
        enum Kind: String { case icon, toolbarLabel }
        let file: String
        let line: Int
        let control: String
        let kind: Kind
        let hasName: Bool
        let hasHelp: Bool

        /// "icon", "icon+name", "icon+name+help", "toolbarLabel+help": the fixture table's shorthand.
        var signature: String { kind.rawValue + (hasName ? "+name" : "") + (hasHelp ? "+help" : "") }
    }

    // MARK: - The guard

    func test_everyIconOnlyControl_hasAnAccessibilityLabel() throws {
        let unnamed = try liveControls().controls.filter { $0.kind == .icon && !$0.hasName }
        XCTAssertEqual(unnamed.map { "\($0.file):\($0.line)" }, [], """
            These controls draw only a symbol and have no .accessibilityLabel, so VoiceOver and Voice \
            Control read a symbol name or nothing. Add the label (and the tooltip).
            """)
    }

    func test_everyIconOnlyControl_andEveryToolbarSymbolButton_hasATooltip() throws {
        let missing = try liveControls().controls.filter { !$0.hasHelp }
        XCTAssertEqual(missing.map { "\($0.file):\($0.line)" }, [], """
            On the Mac an icon-only button, and a toolbar button whose Label shows only its symbol, \
            is identified by its tooltip. Add .macTooltip(…) with the same argument as the control's \
            .accessibilityLabel.
            """)
        let nowPlayingBar = try SourceScanning.swiftSources(under: Self.roots)
            .filter { $0.path.hasSuffix("Views/Components/NowPlayingBar.swift") }
        XCTAssertEqual(nowPlayingBar.count, 1, "NowPlayingBar.swift should be scanned exactly once")
        XCTAssertEqual(Self.directSkipIntervalMetadataReads(in: nowPlayingBar.first?.text ?? ""), [],
                       "NowPlayingBar render metadata should use the intervals cached for this body pass")
    }

    // MARK: - Shared tooltip and player regressions

    func test_sharedTooltip_preservesLocalizationAndOnlyAddsHelpOnMac() throws {
        let source = try source("YourPods/YourPods/Utils/PlatformCompat.swift")
        XCTAssertEqual(Self.tooltipContractViolations(in: source), [],
                       "Tooltip overloads must preserve literal localization and leave iOS hints alone")
        let shared = try SourceScanning.swiftSources(under: ["YourPods/YourPods/Views"])
            .filter { !$0.path.hasSuffix("SyncConflictSheet.swift") }
        let directHelp = shared.flatMap { file in
            SourceScanning.indices(of: ".help(", in: SourceScanning.masked(file.text))
                .map { "\(file.path):\(SourceScanning.line(of: $0, in: Array(file.text)))" }
        }
        XCTAssertEqual(directHelp, [], "Shared controls must not replace iPhone hints with Mac tooltip text")
    }

    func test_tooltipContract_detectsPlatformAndOverloadMutations() {
        let valid = """
        @ViewBuilder
        func macTooltip(_ key: LocalizedStringKey) -> some View {
            #if os(macOS)
            self.help(key)
            #else
            self
            #endif
        }
        @_disfavoredOverload
        @ViewBuilder
        func macTooltip<S: StringProtocol>(_ text: S) -> some View {
            #if os(macOS)
            self.help(text)
            #else
            self
            #endif
        }
        """
        XCTAssertEqual(Self.tooltipContractViolations(in: valid), [])
        let mutations = [
            ("iOS help", valid.replacingOccurrences(of: "os(macOS)", with: "os(iOS)")),
            ("literal localization lost", valid.replacingOccurrences(of: "LocalizedStringKey", with: "String")),
            ("overload priority lost", valid.replacingOccurrences(of: "@_disfavoredOverload", with: "")),
            ("iOS hint overwritten", valid.replacingOccurrences(of: "#else\n    self", with: "#else\n    self.help(text)")),
        ]
        for (why, mutated) in mutations {
            XCTAssertFalse(Self.tooltipContractViolations(in: mutated).isEmpty, why)
        }
    }

    func test_miniPlayerButtons_keepExplicitTraitsAndSpecificIOSHints() throws {
        let bar = try source("YourPods/YourPods/Views/Components/NowPlayingBar.swift")
        let rows = [
            (".accessibilityLabel(\"Open full player\")", ".contextMenu", "Double tap, to open the full player with chapter artwork and controls"),
            (".accessibilityLabel(EpisodeAccessibility.nowPlayingLabel(", "// Chapter indicator", "Double tap, to show episode details"),
        ]
        for (start, end, hint) in rows {
            let range = try XCTUnwrap(bar.range(of: start))
            let tail = bar[range.lowerBound...]
            let stop = try XCTUnwrap(tail.range(of: end))
            let chain = String(tail[..<stop.lowerBound])
            XCTAssertTrue(chain.contains(".accessibilityAddTraits(.isButton)"), start)
            XCTAssertTrue(chain.contains("#else\n") && chain.contains(".accessibilityHint(\"\(hint)\")"), hint)
            XCTAssertFalse(chain.contains(".help("), "iOS specific hint must survive")
        }
        let route = try XCTUnwrap(bar.range(of: "RoutePickerView()"))
        let chain = String(bar[route.lowerBound...].prefix(200))
        XCTAssertFalse(chain.contains(".accessibilityLabel("), "RoutePicker owns one platform label; do not add a phantom stop")
        let picker = try source("YourPods/YourPods/Views/Components/RoutePickerView.swift")
        XCTAssertEqual(picker.components(separatedBy: "view.accessibilityLabel = RoutePickerView.voiceOverLabel").count - 1, 1)
        XCTAssertEqual(picker.components(separatedBy: "view.setAccessibilityLabel(RoutePickerView.voiceOverLabel)").count - 1, 1)
    }

    func test_playerSurfaces_cacheSkipIntervalsForMetadataAndActions() throws {
        let paths = ["Views/Components/NowPlayingBar.swift", "Views/PlayerView.swift", "Views/EpisodeDetailSheet.swift"]
        for path in paths {
            let text = try source("YourPods/YourPods/" + path)
            XCTAssertEqual(Self.directSkipIntervalMetadataReads(in: text), [], path)
            // The cached value is the loaded show's resolved pair, not the global.
            for (interval, direction) in [("skipBackwardSeconds", "backward"), ("skipForwardSeconds", "forward")] {
                let declaration = "let \(interval) = playerManager.audioManager.skipIntervals.\(direction)"
                XCTAssertEqual(text.components(separatedBy: declaration).count - 1, 1, path)
                let remaining = String(SourceScanning.masked(text.replacingOccurrences(of: declaration, with: "")))
                XCTAssertFalse(remaining.contains("settings." + interval), "\(path): seek actions must use the same cached interval as their labels")
                XCTAssertFalse(remaining.contains("skipIntervals." + direction), "\(path): seek actions must use the same cached interval as their labels")
            }
        }
    }

    private func source(_ path: String) throws -> String {
        try String(contentsOf: SourceScanning.repoRoot().appendingPathComponent(path), encoding: .utf8)
    }

    private static func tooltipContractViolations(in source: String) -> [String] {
        let compact = String(SourceScanning.masked(source, keepStrings: true)).filter { !$0.isWhitespace }
        let forms = [
            "@ViewBuilderfuncmacTooltip(_key:LocalizedStringKey)->someView{#ifos(macOS)self.help(key)#elseself#endif}",
            "@_disfavoredOverload@ViewBuilderfuncmacTooltip<S:StringProtocol>(_text:S)->someView{#ifos(macOS)self.help(text)#elseself#endif}",
        ]
        return forms.enumerated().compactMap { compact.contains($0.element) ? nil : "tooltip overload \($0.offset) violates platform/localization contract" }
    }

    // MARK: - Positive controls

    func test_theScan_findsTheIconOnlyControls() throws {
        let live = try liveControls()
        XCTAssertGreaterThanOrEqual(live.views, 60, "Views/ resolved to \(live.views) files — the root moved")
        XCTAssertGreaterThanOrEqual(live.mac, 10, "Mac/ resolved to \(live.mac) files — the root moved")
        let icons = live.controls.filter { $0.kind == .icon }
        XCTAssertGreaterThanOrEqual(icons.count, 40, "found \(icons.count) icon-only controls (51 when this was written) — the scanner stopped matching")
        XCTAssertTrue(icons.contains { $0.hasName }, "no icon-only control is recognised as named — hasName is stuck false")
    }

    func test_theScan_classifiesTheMacRefreshButton() throws {
        let refresh = try XCTUnwrap(
            try liveControls().controls.first { $0.file.hasSuffix("Mac/MacWindowHost.swift") },
            "the Mac window's toolbar Refresh button was not found")
        XCTAssertEqual(refresh.signature, "toolbarLabel+name+help",
                       "Mac/MacWindowHost.swift's Refresh button is the model: a titled symbol with a name and a tooltip")
    }

    func test_scanner_classifiesTheFixtureRows() {
        let rows: [(why: String, source: String, expected: [String])] = [
            ("a trailing label closure with an image", """
             Button { go() } label: { Image(systemName: "xmark") }
             """, ["icon"]),
            ("Button(action:) with a trailing label", """
             Button(action: go) { Image(systemName: "plus") }
             """, ["icon"]),
            ("a Menu with an image label", """
             Menu { Button("A") { } } label: { Image(systemName: "ellipsis") }
             """, ["icon"]),
            ("named and helped", """
             Button { go() } label: { Image(systemName: "xmark") }
                 .buttonStyle(.plain)
                 .accessibilityLabel("Close")
                 .help("Close")
             """, ["icon+name+help"]),
            ("Mac tooltip wrapper counts as help", """
             Button { go() } label: { Image(systemName: "xmark") }
                 .accessibilityLabel("Close")
                 .macTooltip("Close")
             """, ["icon+name+help"]),
            ("named, no tooltip", """
             Menu { Button("A") { } } label: { Image(systemName: "ellipsis") }
                 .accessibilityLabel("More")
             """, ["icon+name"]),
            ("a name on the symbol inside the label counts", """
             Button { go() } label: { Image(systemName: "xmark").accessibilityLabel("Close") }
             """, ["icon+name"]),
            ("a titled button has no label closure", """
             Button("Done") { dismiss() }
             """, []),
            ("a Label is text", """
             Button { go() } label: { Label("Refresh", systemImage: "arrow.clockwise") }
             """, []),
            ("another view in the label may carry text", """
             Button { go() } label: { HStack { Image(systemName: "a"); PodcastRow(podcast: p) } }
             """, []),
            ("a lowercase helper in the label may carry text", """
             Button { go() } label: { Image(systemName: "a"); rowTitles(title, subtitle) }
             """, []),
            ("an iOS-only arm is not compiled on the Mac", """
             #if os(iOS)
             Button { go() } label: { Image(systemName: "xmark") }
             #endif
             """, []),
            ("the else arm of an iOS-only condition is", """
             #if os(iOS)
             Button { go() } label: { Image(systemName: "a") }
             #else
             Button { go() } label: { Image(systemName: "b") }
             #endif
             """, ["icon"]),
            ("a commented-out control", """
             // Button { go() } label: { Image(systemName: "xmark") }
             """, []),
            ("a control named inside a string", """
             let s = "Button { Image(systemName: \\"x\\") }"
             """, []),
            ("an interpolated symbol name and label", """
             Button { go() } label: { Image(systemName: "gobackward.\\(n)") }
                 .accessibilityLabel("Skip back \\(n) seconds")
             """, ["icon+name"]),
            ("a NavigationLink with an image", """
             NavigationLink(destination: Notes()) { Image(systemName: "note.text") }
                 .accessibilityLabel("Notes")
             """, ["icon+name"]),
            ("a trailing-closure modifier before the name", """
             Button { go() } label: { Image(systemName: "a") }
                 .contextMenu { Text("x") }
                 .accessibilityLabel("A")
             """, ["icon+name"]),
            ("a toolbar button drawing a titled symbol", """
             ToolbarItem(placement: .secondaryAction) {
                 Button { go() } label: { Label("Queue Settings", systemImage: "gearshape") }
             }
             """, ["toolbarLabel"]),
            ("the same, named and helped", """
             ToolbarItem { Button { go() } label: { Label("Refresh", systemImage: "arrow.clockwise") }
                 .accessibilityLabel("Refresh").help("Refresh") }
             """, ["toolbarLabel+name+help"]),
            ("a titled symbol outside a toolbar is visible text", """
             VStack { Button { go() } label: { Label("Chapters", systemImage: "list.bullet") } }
             """, []),
            ("a Label inside a Menu's content is a menu item, not a toolbar control", """
             ToolbarItem {
                 Menu {
                     Button { go() } label: { Label("Sort", systemImage: "arrow.up") }
                 } label: { Image(systemName: "ellipsis.circle") }
                 .accessibilityLabel("Options")
             }
             """, ["icon+name"]),
        ]
        for row in rows {
            let found = Self.controls(in: row.source, file: "F.swift").map(\.signature)
            XCTAssertEqual(found, row.expected, row.why)
        }

        let intervalRows: [(why: String, source: String, expected: Int)] = [
            ("direct interval interpolations in Image, accessibility label and help", #"""
             Button {
                 seek(settings.skipBackwardSeconds)
             } label: {
                 Image(systemName: "gobackward.\(settings.skipBackwardSeconds)")
             }
             .accessibilityLabel("Skip back \(settings.skipBackwardSeconds) seconds")
             .help("Skip back \(settings.skipBackwardSeconds) seconds")
             """#, 3),
            ("direct interval inside Mac tooltip", #"""
             .macTooltip("Skip forward \(settings.skipForwardSeconds) seconds")
             """#, 1),
            ("a multiline metadata interpolation", #"""
             .help(
                 "Skip forward \(
                     settings.skipForwardSeconds
                 ) seconds"
             )
             """#, 1),
            ("metadata may use a cached local interval", #"""
             Image(systemName: "gobackward.\(skipBackSeconds)")
                 .accessibilityLabel("Skip back \(skipBackSeconds) seconds")
                 .help("Skip back \(skipBackSeconds) seconds")
             """#, 0),
            ("an event-handler getter is outside render metadata", #"""
             Button {
                 settings.skipBackwardSeconds = settings.skipForwardSeconds
             } label: {
                 Image(systemName: "arrow.left")
             }
             .accessibilityLabel("Skip back \(skipBackSeconds) seconds")
             .help("Skip back \(skipBackSeconds) seconds")
             """#, 0),
            ("literal and commented getter text is ignored", #"""
             // settings.skipBackwardSeconds
             Image(systemName: "settings.skipForwardSeconds")
                 .accessibilityLabel("settings.skipBackwardSeconds")
                 .help("settings.skipForwardSeconds")
             """#, 0),
        ]
        for row in intervalRows {
            XCTAssertEqual(Self.directSkipIntervalMetadataReads(in: row.source).count, row.expected, row.why)
        }
    }

    // MARK: - Scanner

    private static func directSkipIntervalMetadataReads(in source: String) -> [String] {
        let text = SourceScanning.prepared(source)
        let calls = ["Image(", ".accessibilityLabel(", ".help(", ".macTooltip("]
        let intervals = ["settings.skipBackwardSeconds", "settings.skipForwardSeconds"]
        var found: [String] = []
        for call in calls {
            let name = String(call.dropLast())
            for index in SourceScanning.indices(of: call, in: text) {
                let open = index + name.count
                guard let close = SourceScanning.matching(text, open: open) else { continue }
                let arguments = String(text[(open + 1)..<close])
                if intervals.contains(where: arguments.contains) {
                    found.append("\(name):\(SourceScanning.line(of: index, in: text))")
                }
            }
        }
        return found
    }

    private func liveControls() throws -> (controls: [Control], views: Int, mac: Int) {
        let files = try SourceScanning.swiftSources(under: Self.roots)
        let controls = files.flatMap { Self.controls(in: $0.text, file: $0.path) }
        return (controls,
                files.filter { $0.path.contains("/Views/") }.count,
                files.filter { $0.path.contains("/Mac/") }.count)
    }

    private struct Raw {
        let start: Int
        let end: Int
        let kind: String
        let label: Range<Int>
        let chain: Set<String>
    }

    /// Every icon-only control in `source`, and every titled-symbol control drawn directly in a
    /// toolbar item (not inside another control's closures: a `Label` in a `Menu`'s content is a menu
    /// item and renders with text).
    static func controls(in source: String, file: String) -> [Control] {
        let text = SourceScanning.prepared(source)
        let toolbars = toolbarBodies(in: text)
        let raw = rawControls(in: text)
        var out: [Control] = []
        for r in raw {
            let label = String(text[r.label])
            let hasName = r.chain.contains("accessibilityLabel") || label.contains(".accessibilityLabel(")
            let hasHelp = r.chain.contains("help") || r.chain.contains("macTooltip")
                || label.contains(".help(") || label.contains(".macTooltip(")
            let line = SourceScanning.line(of: r.start, in: text)
            let (capitalised, lowercase) = calls(in: Array(label))
            // Whole-word calls, not substrings: `.accessibilityLabel(` on the symbol contains "Label(".
            // Anything that isn't a silent view (Text, Label, a row type) may carry text.
            if capitalised.contains("Image"), capitalised.subtracting(silentViews).isEmpty, lowercase.isEmpty {
                out.append(Control(file: file, line: line, control: r.kind, kind: .icon, hasName: hasName, hasHelp: hasHelp))
            } else if capitalised.contains("Label"), !capitalised.contains("Text"), label.contains("systemImage"),
                      toolbars.contains(where: { $0.contains(r.start) }),
                      !raw.contains(where: { $0.start < r.start && r.start < $0.end }) {
                out.append(Control(file: file, line: line, control: r.kind, kind: .toolbarLabel, hasName: hasName, hasHelp: hasHelp))
            }
        }
        return out
    }

    /// The `{ … }` bodies of every `ToolbarItem` and `ToolbarItemGroup`.
    private static func toolbarBodies(in text: [Character]) -> [Range<Int>] {
        var ranges: [Range<Int>] = []
        var i = 0
        while i < text.count {
            guard text[i] == "T",
                  let end = SourceScanning.wordEnd(text, at: i, "ToolbarItem") ?? SourceScanning.wordEnd(text, at: i, "ToolbarItemGroup")
            else { i += 1; continue }
            var k = SourceScanning.skipSpaces(text, end)
            if k < text.count, text[k] == "(", let close = SourceScanning.matching(text, open: k) {
                k = SourceScanning.skipSpaces(text, close + 1)
            }
            if k < text.count, text[k] == "{", let close = SourceScanning.matching(text, open: k) {
                ranges.append(k..<(close + 1))
            }
            i = end
        }
        return ranges
    }

    /// Every control that has a label closure, with its modifier chain.
    private static func rawControls(in text: [Character]) -> [Raw] {
        var found: [Raw] = []
        var i = 0
        while i < text.count {
            guard text[i].isUppercase, i == 0 || (!SourceScanning.isIdentifier(text[i - 1]) && text[i - 1] != "."),
                  let kind = controlKinds.first(where: { SourceScanning.wordEnd(text, at: i, $0) != nil })
            else { i += 1; continue }
            let start = i
            let afterKind = start + kind.count
            i = afterKind
            let open = SourceScanning.skipSpaces(text, afterKind)
            guard open < text.count, text[open] == "(" || text[open] == "{" else { continue }

            var cursor = open
            var args = ""
            var argsRange = open..<open
            if text[open] == "(" {
                guard let close = SourceScanning.matching(text, open: open) else { continue }
                argsRange = (open + 1)..<close
                args = String(text[argsRange])
                cursor = close + 1
            }

            var closures: [(label: String?, range: Range<Int>)] = []
            while true {
                let next = SourceScanning.skipSpaces(text, cursor)
                if next < text.count, text[next] == "{", let close = SourceScanning.matching(text, open: next) {
                    closures.append((nil, next..<(close + 1)))
                    cursor = close + 1
                    continue
                }
                var j = next
                var name = ""
                while j < text.count, SourceScanning.isIdentifier(text[j]) { name.append(text[j]); j += 1 }
                let colon = SourceScanning.skipSpaces(text, j)
                if !closures.isEmpty, !name.isEmpty, colon < text.count, text[colon] == ":" {
                    let brace = SourceScanning.skipSpaces(text, colon + 1)
                    if brace < text.count, text[brace] == "{", let close = SourceScanning.matching(text, open: brace) {
                        closures.append((name, brace..<(close + 1)))
                        cursor = close + 1
                        continue
                    }
                }
                break
            }

            guard let label = labelRange(kind: kind, text: text, args: args, argsRange: argsRange, closures: closures)
            else { continue }
            found.append(Raw(start: start, end: cursor, kind: kind, label: label,
                             chain: modifierChain(in: text, from: cursor)))
        }
        return found
    }

    /// The label closure: `label: { … }` as a trailing closure or an argument, else the single
    /// trailing closure of a form where that closure is the label (`Button(action:) { … }`,
    /// `NavigationLink(destination:) { … }`, `Toggle(isOn:) { … }`). A titled call has none.
    private static func labelRange(kind: String, text: [Character], args: String, argsRange: Range<Int>,
                                   closures: [(label: String?, range: Range<Int>)]) -> Range<Int>? {
        if let labelled = closures.first(where: { $0.label == "label" }) { return labelled.range }
        if let inArguments = labelClosureInArguments(text, argsRange) { return inArguments }
        guard closures.count == 1, closures[0].label == nil else { return nil }
        let first = args.trimmingCharacters(in: .whitespacesAndNewlines)
        switch kind {
        case "Button": return args.contains("action:") ? closures[0].range : nil
        case "NavigationLink", "Link": return first.hasPrefix("\"") ? nil : closures[0].range
        case "Toggle": return first.hasPrefix("isOn:") ? closures[0].range : nil
        default: return nil
        }
    }

    private static func labelClosureInArguments(_ text: [Character], _ range: Range<Int>) -> Range<Int>? {
        var i = range.lowerBound
        while i < range.upperBound {
            if text[i] == "l", let end = SourceScanning.wordEnd(text, at: i, "label") {
                let colon = SourceScanning.skipSpaces(text, end)
                if colon < range.upperBound, text[colon] == ":" {
                    let brace = SourceScanning.skipSpaces(text, colon + 1)
                    if brace < range.upperBound, text[brace] == "{",
                       let close = SourceScanning.matching(text, open: brace) {
                        return brace..<(close + 1)
                    }
                }
            }
            i += 1
        }
        return nil
    }

    /// The names of the modifiers chained after a control, in order, skipping their arguments and
    /// trailing closures. Only top-level names are kept: what a `.contextMenu { … }` holds is not the
    /// control's.
    private static func modifierChain(in text: [Character], from start: Int) -> Set<String> {
        var names: Set<String> = []
        var p = start
        while true {
            let dot = SourceScanning.skipSpaces(text, p)
            guard dot + 1 < text.count, text[dot] == ".", text[dot + 1].isLetter else { break }
            var r = dot + 1
            var name = ""
            while r < text.count, SourceScanning.isIdentifier(text[r]) { name.append(text[r]); r += 1 }
            names.insert(name)
            var s = r
            let paren = SourceScanning.skipSpaces(text, s, newlines: false)
            if paren < text.count, text[paren] == "(", let close = SourceScanning.matching(text, open: paren) { s = close + 1 }
            let brace = SourceScanning.skipSpaces(text, s, newlines: false)
            if brace < text.count, text[brace] == "{", let close = SourceScanning.matching(text, open: brace) { s = close + 1 }
            p = s
        }
        return names
    }

    /// The capitalised constructors and lowercase non-member calls in a label. Anything beyond the
    /// silent views may be text; a lowercase call may be a helper that returns a view.
    private static func calls(in label: [Character]) -> (capitalised: Set<String>, lowercase: Set<String>) {
        var capitalised: Set<String> = [], lowercase: Set<String> = []
        var i = 0
        while i < label.count {
            let c = label[i]
            guard c.isLetter || c == "_", i == 0 || (!SourceScanning.isIdentifier(label[i - 1]) && label[i - 1] != ".")
            else { i += 1; continue }
            var j = i
            while j < label.count, SourceScanning.isIdentifier(label[j]) { j += 1 }
            let word = String(label[i..<j])
            let k = SourceScanning.skipSpaces(label, j)
            if k < label.count {
                if c.isUppercase, label[k] == "(" || label[k] == "{" { capitalised.insert(word) }
                else if c.isLowercase, label[k] == "(", !notCalls.contains(word) { lowercase.insert(word) }
            }
            i = j
        }
        return (capitalised, lowercase)
    }
}
