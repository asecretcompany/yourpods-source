import XCTest

/// `.onTapGesture` makes a view clickable but not focusable: Tab, Space, Return and Voice Control
/// skip it, and VoiceOver on the Mac needs a trait bolted on. A control is a `Button`
/// (`.buttonStyle(.plain)` keeps the look). Five rows were once click-only.
///
/// There is no allowlist. A future legitimate use (a background tap that dismisses something) gets
/// a construct-scoped exemption with a reason in this file, not a file-wide one.
///
/// Scope, stated: it reads `.onTapGesture` only. `.gesture(TapGesture()…)` and `.onLongPressGesture`
/// are out of reach; the mini player's seek bar `DragGesture` and the Home card's long
/// press are covered elsewhere.
final class MacTapGestureGuardTests: XCTestCase {

    static let roots = ["YourPods/YourPods"]

    /// `file:line` for every `.onTapGesture` the Mac compiles.
    static func violations(in source: String, file: String) -> [String] {
        let text = SourceScanning.prepared(source)
        let name = ".onTapGesture"
        return SourceScanning.indices(of: name, in: text).compactMap { index in
            let end = index + name.count
            if end < text.count, SourceScanning.isIdentifier(text[end]) { return nil }
            return "\(file):\(SourceScanning.line(of: index, in: text))"
        }
    }

    func test_scanner_classifiesTheFixtureRows() {
        let rows: [(why: String, source: String, expected: Int)] = [
            ("a tap gesture on a row", "HStack { Text(\"x\") }.onTapGesture { go() }", 1),
            ("a counted tap gesture", ".onTapGesture(count: 2) { go() }", 1),
            ("two on separate lines", "A()\n.onTapGesture { a() }\nB()\n.onTapGesture { b() }", 2),
            ("a comment", "// .onTapGesture { go() } was the old shape", 0),
            ("inside a string", "let s = \".onTapGesture\"", 0),
            ("an iOS-only arm is not compiled on the Mac", "#if os(iOS)\n.onTapGesture { go() }\n#endif", 0),
            ("a Button is the fix", "Button(action: go) { Text(\"x\") }.buttonStyle(.plain)", 0),
            ("a longer name is a different modifier", ".onTapGestureCount { }", 0),
        ]
        for row in rows {
            XCTAssertEqual(Self.violations(in: row.source, file: "F.swift").count, row.expected, row.why)
        }
    }

    func test_queueItemRow_keepsItsButtonAccessibilityTrait() throws {
        let files = try SourceScanning.swiftSources(under: Self.roots)
        let source = try XCTUnwrap(files.first(where: { $0.path == "YourPods/YourPods/Views/QueueView.swift" })?.text)
        let text = SourceScanning.prepared(source)
        let marker = "struct QueueItemRow: View"
        let start = try XCTUnwrap(SourceScanning.indices(of: marker, in: text).first)
        let openingBrace = try XCTUnwrap((start..<text.count).first { text[$0] == "{" })
        let closingBrace = try XCTUnwrap(SourceScanning.matching(text, open: openingBrace))
        let row = String(text[start...closingBrace])

        XCTAssertTrue(
            row.contains(".accessibilityAddTraits(isNowPlaying ? [.isButton, .isSelected] : .isButton)"),
            "QueueItemRow must expose its activation Button trait while preserving Now Playing's selected trait"
        )
    }

    func test_noViewInTheMacRenderedTreeReactsToAClickWithoutBeingFocusable() throws {
        let files = try SourceScanning.swiftSources(under: Self.roots)
        XCTAssertGreaterThanOrEqual(files.count, 200, "YourPods/YourPods resolved to \(files.count) files — the root moved, the guard is blind")
        let found = files.flatMap { Self.violations(in: $0.text, file: $0.path) }
        XCTAssertEqual(found, [], "Use a Button(.plain). A tap gesture is not reachable from the keyboard or Voice Control.")
    }
}
