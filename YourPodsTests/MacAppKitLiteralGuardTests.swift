import XCTest

/// Raw English handed to an AppKit title API in the Mac-only files never reaches a string catalog,
/// so all five translations silently show it in English. `Mac/MacDockMenu.swift` is the model:
/// every title goes through `String(localized:)`.
///
/// Scope, stated: it reads single statements in `Mac/` only. SwiftUI literals in `Mac/` are
/// `BareLiteralCatalogGuardTests`'. A title built in another file and passed in is out of reach.
final class MacAppKitLiteralGuardTests: XCTestCase {

    static let roots = ["YourPods/YourPods/Mac"]

    /// (name, pattern) on masked text: string contents are blanked, so a non-empty literal is a
    /// quote followed by blanks, and `(?!\")` after the opening quote spares the empty literal.
    private static let rules: [(name: String, pattern: String)] = [
        ("NSMenuItem title", #"NSMenuItem\(\s*title:\s*"(?!")"#),
        ("NSMenu title", #"NSMenu\(\s*title:\s*"(?!")"#),
        ("title-like property", #"\.(messageText|informativeText|toolTip|prompt|title|badgeLabel|stringValue)\s*=\s*"(?!")"#),
        ("alert button", #"addButton\(\s*withTitle:\s*"(?!")"#),
        ("accessibility text", #"setAccessibility(Label|Help|Title|Value)\(\s*"(?!")"#),
    ]

    /// One line per raw literal handed to an AppKit title API: `file:line: rule`.
    static func violations(in source: String, file: String) -> [String] {
        let text = String(SourceScanning.masked(source))
        var found: [String] = []
        for rule in rules {
            let regex = try! NSRegularExpression(pattern: rule.pattern)
            for match in regex.matches(in: text, range: NSRange(text.startIndex..., in: text)) {
                let before = (text as NSString).substring(to: match.range.location)
                let line = before.filter { $0 == "\n" }.count + 1
                found.append("\(file):\(line): \(rule.name)")
            }
        }
        return found
    }

    func test_scanner_classifiesTheFixtureRows() {
        let rows: [(why: String, source: String, expected: Int)] = [
            ("a raw menu item title", #"let item = NSMenuItem(title: "Play", action: nil, keyEquivalent: "")"#, 1),
            ("a raw tooltip", #"item.toolTip = "Refresh""#, 1),
            ("a raw alert message", #"alert.messageText = "Quit?""#, 1),
            ("a raw alert button", #"alert.addButton(withTitle: "Quit")"#, 1),
            ("a raw accessibility label", #"button.setAccessibilityLabel("Play")"#, 1),
            ("a raw NSMenu title", #"let menu = NSMenu(title: "Dock")"#, 1),
            ("a title wrapped across lines", "NSMenuItem(\n    title: \"Play\",\n    action: nil, keyEquivalent: \"\")", 1),
            ("localized through String(localized:)", #"NSMenuItem(title: String(localized: "Play"), action: nil, keyEquivalent: "")"#, 0),
            ("a title from a helper", "NSMenuItem(title: title(for: command, isPlaying: isPlaying), action: action, keyEquivalent: \"\")", 0),
            ("an empty title", #"window.title = """#, 0),
            ("a comment", #"// item.toolTip = "Refresh" would be a violation"#, 0),
            ("text inside a string", #"let note = "NSMenuItem(title: \"x\")""#, 0),
            ("a property read, not assigned", "let t = item.title", 0),
        ]
        for row in rows {
            XCTAssertEqual(Self.violations(in: row.source, file: "F.swift").count, row.expected, row.why)
        }
    }

    func test_noMacSourceHandsRawEnglishToAppKit() throws {
        let files = try SourceScanning.swiftSources(under: Self.roots)
        XCTAssertGreaterThanOrEqual(files.count, 10, "Mac/ resolved to \(files.count) files — the root moved, the guard is blind")
        let found = files.flatMap { Self.violations(in: $0.text, file: $0.path) }
        XCTAssertEqual(found, [], "raw English handed to AppKit — wrap it in String(localized:) and add the key")
    }
}
