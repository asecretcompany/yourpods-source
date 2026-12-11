import XCTest

/// Guards that no toolbar control ships as an unnamed icon.
///
/// A `ToolbarItem` whose label closure holds only an `Image(systemName:)` has
/// no text for VoiceOver to read, so the system falls back to whatever it can
/// infer from the symbol — "plus", "ellipsis circle" — or to nothing at all.
/// The control is still reachable and still activates; it simply has no name,
/// which is the failure mode that never shows up in a screenshot review.
///
/// Six of these were shipping when this guard was written (2026-08-31), and
/// the one that prompted it is instructive: `LibraryView`'s `ellipsis.circle`
/// menu is the *only* way to reach the newly added library sort, so a
/// feature written and tested that week was, for a VoiceOver user, behind an
/// unnamed door.
///
/// ## What counts as named
///
/// Anything that puts text in the label — `Text`, `Label(_:systemImage:)`, a
/// plain `Button("Done")` — is fine and is not flagged; only an icon-only
/// closure is. The name may then be supplied by an `.accessibilityLabel`
/// applied to that control.
///
/// ## Scope limits, stated rather than implied
///
/// This reads source text, so it knows nothing about what the strings say. It
/// cannot tell you a label is wrong, stale, or untranslated —
/// `LocalizedKeyCatalogGuardTests` and `LocalizationAccessibilityGuardTests`
/// cover the string itself. It also only looks inside toolbar items: an
/// icon-only button in a view's body is out of scope here.
///
/// The "which control does this modifier belong to" question is answered by a
/// heuristic — modifiers between a label closure and the next `Button` / `Menu`
/// / `NavigationLink` in the same toolbar item. That is right for every shape
/// in this repo today, and it errs toward *accepting* a label rather than
/// inventing a violation.
final class ToolbarAccessibilityGuardTests: XCTestCase {

    /// One icon-only toolbar control, named or not.
    struct Control {
        let file: String
        let line: Int
        let hasAccessibilityLabel: Bool
    }

    // MARK: - The guard

    func test_everyIconOnlyToolbarControl_hasAnAccessibilityLabel() throws {
        let unnamed = try Self.iconOnlyToolbarControls()
            .filter { !$0.hasAccessibilityLabel }
            .map { "\($0.file):\($0.line)" }

        XCTAssertEqual(
            unnamed, [],
            "these toolbar controls are an icon with no VoiceOver name — add "
            + ".accessibilityLabel(String(localized: \"a11y.…\", …)) to each, or give the "
            + "label closure real text"
        )
    }

    /// Positive control. A scan that matched nothing — through a renamed
    /// modifier, a SwiftUI syntax change, or a typo in the marker — would make
    /// the assertion above pass vacuously and stay green forever.
    func test_theScan_findsToolbarControls() throws {
        let all = try Self.iconOnlyToolbarControls()
        XCTAssertGreaterThanOrEqual(
            all.count, 5,
            "found only \(all.count) icon-only toolbar controls in the whole app — the scan has "
            + "almost certainly stopped matching, which would make the guard above vacuous"
        )
    }

    /// Second positive control, on the half the first one cannot see: the scan
    /// must be able to tell a named control from an unnamed one. If
    /// `hasAccessibilityLabel` were stuck at `true`, both tests above would
    /// still pass.
    func test_theScan_recognisesAnAccessibilityLabel() throws {
        let named = try Self.iconOnlyToolbarControls().filter(\.hasAccessibilityLabel)
        XCTAssertFalse(
            named.isEmpty,
            "the scan found no *labelled* icon-only toolbar control anywhere — it is no longer "
            + "reading .accessibilityLabel, so the guard cannot fail"
        )
    }

    // MARK: - Scanner

    private static func iconOnlyToolbarControls() throws -> [Control] {
        var found: [Control] = []
        let root = repoRoot().appendingPathComponent("YourPods/YourPods")
        guard let files = FileManager.default.enumerator(at: root, includingPropertiesForKeys: nil) else {
            throw ScanError.enumerationFailed
        }

        for case let url as URL in files where url.pathExtension == "swift" {
            let source = try String(contentsOf: url, encoding: .utf8)
            let relative = url.path.replacingOccurrences(of: repoRoot().path + "/", with: "")

            // "ToolbarItem" is a prefix of "ToolbarItemGroup", so one marker
            // covers both spellings.
            for item in blocks(in: source, openedAfter: "ToolbarItem") {
                for label in blocks(in: item.body, openedAfter: "label: {") {
                    guard isIconOnly(label.body) else { continue }
                    found.append(Control(
                        file: relative,
                        line: source[..<item.startIndex].filter(\.isNewline).count + 1,
                        hasAccessibilityLabel: modifiers(after: label, in: item.body)
                            .contains(".accessibilityLabel")
                    ))
                }
            }
        }
        return found.sorted { ($0.file, $0.line) < ($1.file, $1.line) }
    }

    /// A label closure is icon-only when it draws a symbol and no text.
    /// `Label(_:systemImage:)` carries its own title, so it counts as text.
    private static func isIconOnly(_ label: String) -> Bool {
        label.contains("Image(systemName:")
            && !label.contains("Text(")
            && !label.contains("Label(")
    }

    /// The modifiers that belong to this control: everything between the end of
    /// its label closure and the next control in the same toolbar item. See the
    /// scope note in the class doc — this is the heuristic half.
    private static func modifiers(after label: Block, in item: String) -> String {
        let tail = String(item[label.endIndex...])
        let nextControl = ["Button", "Menu", "NavigationLink"]
            .compactMap { tail.range(of: $0)?.lowerBound }
            .min()
        return nextControl.map { String(tail[..<$0]) } ?? tail
    }

    // MARK: - Balanced-brace block scanning

    struct Block {
        let startIndex: String.Index   // start of the matched marker
        let endIndex: String.Index     // just past the closing brace
        let body: String               // the braces and everything between
    }

    /// Every `{ … }` block opened at or after an occurrence of `marker`, with
    /// braces balanced so a nested closure does not end the block early.
    private static func blocks(in source: String, openedAfter marker: String) -> [Block] {
        var out: [Block] = []
        var searchFrom = source.startIndex

        while searchFrom < source.endIndex,
              let match = source.range(of: marker, range: searchFrom..<source.endIndex),
              let open = source[match.lowerBound...].firstIndex(of: "{") {
            var depth = 0
            var index = open
            var close: String.Index?

            while index < source.endIndex {
                if source[index] == "{" { depth += 1 }
                if source[index] == "}" {
                    depth -= 1
                    if depth == 0 { close = source.index(after: index); break }
                }
                index = source.index(after: index)
            }

            guard let close else { break }
            out.append(Block(startIndex: match.lowerBound,
                             endIndex: close,
                             body: String(source[open..<close])))
            searchFrom = close
        }
        return out
    }

    private enum ScanError: Error { case enumerationFailed }

    private static func repoRoot() -> URL {
        var root = URL(fileURLWithPath: #filePath)  // …/YourPodsTests/ThisFile.swift
        root.deleteLastPathComponent()              // …/YourPodsTests
        root.deleteLastPathComponent()              // repo root
        return root
    }
}
