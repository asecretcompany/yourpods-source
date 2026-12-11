import XCTest

/// Text and VoiceOver hints the Mac shows or speaks must not tell the user to tap, double tap or
/// pull to refresh, or point at a lock screen or a phone. Each such place has an inline
/// `#if os(macOS)` arm with wording that says what happens; the iOS arm keeps its text, and this
/// guard reads only what the Mac compiles.
///
/// Scope, stated: it reads string-literal text in `Views/`, `Mac/` and `Utils/EpisodeAccessibility.swift`
/// (the one Utils file whose copy reaches every episode row) after comments are blanked and the
/// iOS-only arms dropped. `Utils/CarPlayCopy.swift` and `Utils/ErrorCopy.swift` say "phone" and
/// "Lock Screen" for CarPlay and the lock screen and are not scanned. A `String` built elsewhere is
/// out of reach. "swipe" is not in the pattern, by design.
final class MacWordingGuardTests: XCTestCase {

    static let roots = ["YourPods/YourPods/Views", "YourPods/YourPods/Mac", "YourPods/YourPods/Tips"]

    /// Lines that may keep a banned word, each with the file it lives in, the fragment that
    /// identifies the line, and why. Construct-scoped: a fragment, not a file.
    static let allowed: [(file: String, fragment: String, why: String)] = [
        ("Views/SettingsView.swift", "double/triple-tap", "the AirPods gesture on the headphones, not an instruction to touch the screen"),
        ("Views/SettingsView.swift", "one-tap export", "an idiom for a single action"),
        ("Views/Settings/CarPlayControlsSettingsView.swift", "tap More", "the CarPlay settings screen is not shown on the Mac"),
    ]

    private static let pattern = try? NSRegularExpression(
        pattern: #"\b(double[- ]?tap|tap(?:s|ping)?|pull[- ]to[- ]refresh|lock screen|your phone)\b"#,
        options: [.caseInsensitive])

    /// `file:line: <the line>` for every banned word on a line the Mac compiles, minus `allowed`.
    static func violations(in source: String, file: String) -> [String] {
        guard let pattern else {
            XCTFail("Mac wording guard regular expression did not compile")
            return ["\(file):0: guard regular expression failed to compile"]
        }
        let string = String(SourceScanning.prepared(source, keepStrings: true))
        let lines = string.components(separatedBy: "\n")
        var found: [String] = []
        for (index, line) in lines.enumerated() {
            let range = NSRange(line.startIndex..., in: line)
            guard pattern.firstMatch(in: line, range: range) != nil else { continue }
            if allowed.contains(where: { file.hasSuffix($0.file) && line.contains($0.fragment) }) { continue }
            found.append("\(file):\(index + 1): \(line.trimmingCharacters(in: .whitespaces))")
        }
        return found
    }

    func test_scanner_classifiesTheFixtureRows() {
        let rows: [(why: String, source: String, file: String, expected: Int)] = [
            ("a double-tap hint", #".accessibilityHint("Double tap to play")"#, "Views/A.swift", 1),
            ("a hyphenated double-tap", #".accessibilityHint("Double-tap to change your password")"#, "Views/A.swift", 1),
            ("a Tap instruction in text", #"Text("Tap + to search and add podcasts.")"#, "Views/A.swift", 1),
            ("pull-to-refresh", #"Text("Pull-to-refresh bypasses cache.")"#, "Views/A.swift", 1),
            ("your phone", #"Text("no data leaves your phone.")"#, "Views/A.swift", 1),
            ("lock screen", #"Text("lock screen previous/next")"#, "Views/A.swift", 1),
            ("the Mac arm of a conditional", "#if os(macOS)\nText(\"Click + to search.\")\n#else\nText(\"Tap + to search.\")\n#endif", "Views/A.swift", 0),
            ("an identifier that merely contains Tap", "view.onTapGesture { go() }", "Views/A.swift", 0),
            ("a longer word", #"Text("Stapler")"#, "Views/A.swift", 0),
            ("a comment", "// Double tap to play was the old hint", "Views/A.swift", 0),
            ("an allowlisted line in its file", #"Text("Controls AirPods double/triple-tap and the media keys.")"#, "Views/SettingsView.swift", 0),
            ("the same line in another file", #"Text("Controls AirPods double/triple-tap and the media keys.")"#, "Views/Other.swift", 1),
        ]
        for row in rows {
            XCTAssertEqual(Self.violations(in: row.source, file: row.file).count, row.expected, row.why)
        }
    }

    func test_noMacScreenOrHintTellsTheUserToTap() throws {
        let hintFile = try SourceScanning.swiftSources(under: ["YourPods/YourPods/Utils"])
            .filter { $0.path.hasSuffix("/Utils/EpisodeAccessibility.swift") }
        XCTAssertEqual(hintFile.count, 1, "Utils/EpisodeAccessibility.swift was not found — its hint is unguarded")
        let files = try SourceScanning.swiftSources(under: Self.roots) + hintFile
        XCTAssertGreaterThanOrEqual(files.count, 70, "the roots resolved to \(files.count) files (87 when written) — the guard is blind")
        let found = files.flatMap { Self.violations(in: $0.text, file: $0.path) }
        XCTAssertEqual(found, [], """
            iOS gesture wording on a screen the Mac shows. Give the line an `#if os(macOS)` arm that says \
            what happens ("Plays the episode", "Click + to …") and add its key with add_app_keys.py. \
            The retired curated-playlist screen is removed from this tree.
            """)
    }
}
