import XCTest

/// Structural guard for one VoiceOver failure class: a control whose *only*
/// "selected" cue is a colour swap.
///
/// A capsule that turns accent-coloured, a chip that fills in, a row whose text
/// goes white — sighted users read all three instantly, and VoiceOver reads none
/// of them. Without `.accessibilityAddTraits(.isSelected)` every option in the
/// group is announced identically, so there is no way to hear which one is
/// active.
///
/// This has now happened three times: the Library filter chips, the full
/// player's speed grid and the mini-bar's speed grid (all fixed during 26.9.0).
/// Three instances is a class, and a hand-kept list of the
/// sites already found is exactly the shape of fix that let the third one
/// happen — so this scans instead.
///
/// **Scope, stated so a green run is not over-read.** This catches the pattern
/// where the cue is driven by a binding *named* `isSelected`, which is the house
/// idiom. It does NOT catch an inline comparison — `filterMode == filter ? .bold
/// : .regular`, the exact shape of the filter-chip bug — because matching that
/// without drowning in false positives needs a real parser, not a regex. A pass
/// here means "no `isSelected`-named site regressed", never "every selectable
/// control in the app is accessible".
final class SelectionTraitGuardTests: XCTestCase {

    private static let excludedFileName = "SelectionTraitGuardTests.swift"

    /// A line that paints selection state.
    private static let cue = try! NSRegularExpression(pattern: #"isSelected\s*\?"#)
    /// …through a colour/fill modifier, i.e. a purely visual signal.
    private static let visualModifier = try! NSRegularExpression(
        pattern: #"\.(background|foregroundColor|foregroundStyle|fill|tint)\s*\("#)

    /// How far from the cue the trait may sit. The trait goes on the enclosing
    /// `Button` / row, so it is typically a few lines below the label's last
    /// modifier; 20 each way covers every current site with room to spare.
    private static let windowRadius = 20

    private func appSourceRoot() -> URL {
        var repoRoot = URL(fileURLWithPath: #filePath)   // …/YourPodsTests/ThisFile.swift
        repoRoot.deleteLastPathComponent()               // …/YourPodsTests
        repoRoot.deleteLastPathComponent()               // repo root
        return repoRoot.appendingPathComponent("YourPods/YourPods")
    }

    // MARK: - Scanner

    /// Every `isSelected ? …` colour site in `contents`, paired with whether an
    /// `.accessibilityAddTraits(… isSelected …)` sits within `windowRadius`.
    static func selectionSites(in contents: String) -> [(line: Int, text: String, hasTrait: Bool)] {
        let lines = contents.components(separatedBy: "\n")
        var out: [(Int, String, Bool)] = []

        for (index, line) in lines.enumerated() {
            guard matches(Self.cue, line), matches(Self.visualModifier, line) else { continue }

            let low = max(0, index - windowRadius)
            let high = min(lines.count, index + windowRadius + 1)
            let window = lines[low..<high].joined(separator: "\n")

            var hasTrait = false
            if let traitRange = window.range(of: "accessibilityAddTraits") {
                // Only the trait's own argument counts — an `.isSelected` a
                // hundred lines later must not vouch for this site.
                let argument = window[traitRange.upperBound...].prefix(120)
                hasTrait = argument.contains("isSelected")
            }
            out.append((index + 1, line.trimmingCharacters(in: .whitespaces), hasTrait))
        }
        return out
    }

    private static func matches(_ regex: NSRegularExpression, _ line: String) -> Bool {
        regex.firstMatch(in: line, range: NSRange(line.startIndex..., in: line)) != nil
    }

    // MARK: - Tests

    func test_everyVisualOnlySelectionCue_alsoAnnouncesTheState() throws {
        let root = appSourceRoot()
        let files = FileManager.default.enumerator(at: root, includingPropertiesForKeys: nil)?
            .compactMap { $0 as? URL }
            .filter { $0.pathExtension == "swift" && $0.lastPathComponent != Self.excludedFileName } ?? []

        // Sanity floor: a scanner misrooted to one leaf folder would otherwise
        // pass by finding nothing. ~170 files live under YourPods/YourPods.
        XCTAssertGreaterThan(files.count, 50,
            "found only \(files.count) .swift files under \(root.path) — appSourceRoot() is likely wrong")

        var gaps: [String] = []
        var checked = 0
        for file in files {
            guard let contents = try? String(contentsOf: file, encoding: .utf8) else { continue }
            for site in Self.selectionSites(in: contents) {
                checked += 1
                if !site.hasTrait {
                    gaps.append("\(file.lastPathComponent):\(site.line)  \(site.text)")
                }
            }
        }

        // If this ever drops to zero the scanner has stopped finding the idiom
        // (renamed binding, reformatted call) and is silently vouching for
        // nothing — that is a failure, not a pass.
        XCTAssertGreaterThan(checked, 0,
            "scanner found no `isSelected ? …` colour sites at all — the idiom moved and this guard is now inert")

        XCTAssertTrue(gaps.isEmpty, """
        Selection state is painted but never announced — VoiceOver users cannot tell \
        which option is active. Add `.accessibilityAddTraits(isSelected ? .isSelected : [])` \
        to the enclosing control:

          \(gaps.sorted().joined(separator: "\n  "))
        """)
    }

    /// The scanner must be able to fail. Feeds it the exact pre-fix shape of the
    /// speed-grid bug and requires a gap, then the post-fix shape and requires none —
    /// otherwise a green suite above proves only that the regex matches nothing.
    func test_scanner_flagsAColourOnlyCue_andClearsWhenTheTraitIsAdded() {
        let broken = """
        Button {
            playerManager.setPlaybackRate(Float(speed))
        } label: {
            Text(DurationFormatting.speed(speed))
                .background(isSelected ? Color.accentColor : Color.gray.opacity(0.2))
                .foregroundColor(isSelected ? .white : .primary)
        }
        """
        let brokenSites = Self.selectionSites(in: broken)
        XCTAssertEqual(brokenSites.count, 2, "scanner missed the colour-only cues")
        XCTAssertTrue(brokenSites.allSatisfy { !$0.hasTrait }, "scanner vouched for an untraited site")

        let fixed = broken + "\n.accessibilityAddTraits(isSelected ? .isSelected : [])"
        let fixedSites = Self.selectionSites(in: fixed)
        XCTAssertEqual(fixedSites.count, 2)
        XCTAssertTrue(fixedSites.allSatisfy { $0.hasTrait }, "scanner ignored a trait that is right there")
    }

    /// A trait far outside the window must not vouch for the cue — otherwise the
    /// guard passes on any file that happens to use `.isSelected` somewhere.
    func test_scanner_doesNotAcceptADistantTrait() {
        let padding = String(repeating: "// filler\n", count: 40)
        let distant = """
        .background(isSelected ? Color.accentColor : Color.gray)
        \(padding)
        .accessibilityAddTraits(isSelected ? .isSelected : [])
        """
        let sites = Self.selectionSites(in: distant)
        XCTAssertEqual(sites.count, 1)
        XCTAssertFalse(sites[0].hasTrait, "a trait 40 lines away vouched for an unrelated cue")
    }
}
