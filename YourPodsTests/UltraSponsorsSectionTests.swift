import SwiftUI
import XCTest
#if os(iOS)
import UIKit
#endif
@testable import YourPods

/// "Sponsors heard in this episode", the block at the end of Ultra's summary: the layout
/// decisions (`UltraSponsorsLayout`), the view's size where size is the behaviour (nothing at all for no names; expanded unless the
/// listener picked collapsed), the one binding that may write the synced `ultraSponsorsCollapsed`, the catalog entries, and where
/// the results view draws the block. iOS only: it hosts views, so it is not compiled into `YourPodsMacTests`.
final class UltraSponsorsSectionTests: XCTestCase {

    private static let sectionPath = "YourPods/YourPods/Views/Ultra/UltraSponsorsSection.swift"
    private static let resultsPath = "YourPods/YourPods/Views/Ultra/UltraEpisodeResultsView.swift"
    private static let catalogPath = "YourPods/YourPods/Localizable.xcstrings"
    private static let sponsorKeys = ["ultra.results.sponsors", "ultra.results.sponsors.collapsed", "ultra.results.sponsors.footnote"]
    private static let fiveNames = ["GiveDirectly", "Fin", "LMNT", "Wispr Flow", "Shop"]
    private static let key = "ultraSponsorsCollapsed"

    // MARK: Fixtures

    private func source(_ path: String) throws -> String {
        try String(contentsOf: SourceScanning.repoRoot().appendingPathComponent(path), encoding: .utf8)
    }

    /// A settings owner on a defaults suite of its own, so nothing here reads or writes the real defaults.
    private func isolatedSettings() -> (settings: SettingsManager, defaults: UserDefaults) {
        let suite = "UltraSponsorsSectionTests-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite) ?? .standard
        defaults.removePersistentDomain(forName: suite)
        return (SettingsManager(defaults: defaults), defaults)
    }

    /// A `Binding<Bool>` over a local variable, and a way to read the variable.
    private final class Box {
        var value: Bool
        init(_ value: Bool) { self.value = value }
        var binding: Binding<Bool> { Binding(get: { self.value }, set: { self.value = $0 }) }
    }

    // MARK: - The layout

    func test_sponsorsLayout_namesAndLine() {
        let sponsors = Self.fiveNames.map { UltraSponsor(name: $0) }
        XCTAssertEqual(UltraSponsorsLayout.names(sponsors), Self.fiveNames, "the names keep the order they were heard in")
        // The dot is joined to the name before it with a no-break space (U+00A0), so a wrapped line never starts with a lone "·".
        XCTAssertEqual(UltraSponsorsLayout.line(Self.fiveNames), "GiveDirectly\u{00A0}· Fin\u{00A0}· LMNT\u{00A0}· Wispr Flow\u{00A0}· Shop")
        XCTAssertEqual(UltraSponsorsLayout.line(["Fin"]), "Fin", "EDGE: one name has no separator")
    }

    @MainActor
    func test_sponsorsBlock_drawsNothing_forNoNames_table() {
        let rows: [(sponsors: [UltraSponsor]?, expected: [String], why: String)] = [
            (nil, [], "no field: nothing"),
            ([], [], "EDGE: an empty list is the same as none"),
            ([UltraSponsor(name: "Fin")], ["Fin"], "one sponsor is a block"),
        ]
        for row in rows {
            XCTAssertEqual(UltraSponsorsLayout.names(row.sponsors), row.expected, row.why)
        }
        #if os(iOS)
        XCTAssertEqual(height(UltraSponsorsSection(names: [])), 0, "no names: the view has no height, not even a header")
        // The call site's chain (modifiers included) inside the summary's stack adds nothing for no names: every episode has none
        // until the server sends a list, and a gap there would be seen on every one of them. Measured at the ideal height (what a
        // ScrollView gives it), and at the full proposal.
        let caveat = Text(verbatim: "The caveat")
        func stack(_ withBlock: Bool) -> some View {
            VStack(alignment: .leading, spacing: 8) {
                caveat
                if withBlock { UltraSponsorsSection(names: UltraSponsorsLayout.names(nil)).padding(.top, 8) }
            }
        }
        XCTAssertGreaterThan(height(stack(false)), 0, "control: the caveat alone has a height")
        XCTAssertEqual(height(stack(true)), height(stack(false)), "an empty block leaves no gap under the caveat")
        XCTAssertEqual(height(stack(true).fixedSize(horizontal: false, vertical: true)),
                       height(stack(false).fixedSize(horizontal: false, vertical: true)), "nor at its ideal height")
        // An `.equatable()` here would add the stack's spacing for a child that draws nothing (measured: +8 pt, +16 with the padding).
        // Control: the same stack with the wrapper is taller, so this test would notice the wrapper coming back.
        let wrapped = VStack(alignment: .leading, spacing: 8) { caveat; UltraSponsorsSection(names: []).equatable().padding(.top, 8) }
        XCTAssertGreaterThan(height(wrapped), height(stack(false)), "control: an EquatableView child leaves a gap")
        #endif
    }

    @MainActor
    func test_sponsorsBlock_isEquatableOnItsNames() {
        XCTAssertEqual(UltraSponsorsSection(names: ["A", "B"]), UltraSponsorsSection(names: ["A", "B"]))
        XCTAssertNotEqual(UltraSponsorsSection(names: ["A", "B"]), UltraSponsorsSection(names: ["B", "A"]), "the order is part of the names")
        XCTAssertNotEqual(UltraSponsorsSection(names: ["A"]), UltraSponsorsSection(names: []))
    }

    func test_sponsorsBlock_speaksTheNamesAsAList() {
        let rows: [(names: [String], locale: String, expected: String)] = [
            (["A", "B", "C"], "en_US", "A, B, and C"),
            (["A", "B"], "en_US", "A and B"),
            (["A"], "en_US", "A"),
            (["A", "B", "C"], "de_DE", "A, B und C"),
        ]
        for row in rows {
            XCTAssertEqual(UltraSponsorsLayout.spoken(row.names, locale: Locale(identifier: row.locale)), row.expected, row.locale)
        }
    }

    // MARK: - Expanded unless picked, and the one writer

    /// Review Focus 5. Without a `SettingsManager` (a Mac sheet inherits no environment) the block draws, expanded, from its own state.
    @MainActor
    func test_sponsorsBlock_withoutSettings_isExpanded_andTogglesLocally() throws {
        #if os(iOS)
        let bare = height(UltraSponsorsSection(names: Self.fiveNames))
        XCTAssertGreaterThan(bare, 0, "without settings the block still draws")
        let (settings, _) = isolatedSettings()
        XCTAssertEqual(height(UltraSponsorsSection(names: Self.fiveNames).environment(settings)), bare,
                       "expanded without settings is as tall as expanded with a settings owner that never picked")
        #endif
        // The binding with no settings is the local state, both ways.
        let local = Box(true)
        let binding = UltraSponsorsSection.expanded(settings: nil, local: local.binding)
        XCTAssertTrue(binding.wrappedValue, "starts expanded")
        binding.wrappedValue = false
        XCTAssertFalse(local.value, "a toggle moves the local state")
        XCTAssertFalse(binding.wrappedValue)
        binding.wrappedValue = true
        XCTAssertTrue(local.value)

        // The source shape: an optional read (never traps in a sheet that inherits nothing) and a local fallback.
        let code = String(SourceScanning.masked(try source(Self.sectionPath))).filter { !$0.isWhitespace }
        XCTAssertTrue(code.contains("@Environment(SettingsManager.self)privatevarsettings:SettingsManager?"),
                      "the block reads SettingsManager as an optional, as a Mac sheet inherits no environment")
        XCTAssertTrue(code.contains("@Stateprivatevarlocal"), "and falls back to local state")
    }

    /// The setting is synced: a write is a pick that goes to the listener's other devices. Only a toggle may write it.
    @MainActor
    func test_theBinding_writesTheSyncedSetting_onlyFromAToggle_andInverted() {
        let (settings, defaults) = isolatedSettings()
        let local = Box(true)
        let binding = UltraSponsorsSection.expanded(settings: settings, local: local.binding)

        // Building and reading the binding picks nothing.
        XCTAssertTrue(binding.wrappedValue, "never picked: expanded")
        XCTAssertNil(defaults.object(forKey: Self.key))
        XCTAssertNil(settings.asProfilePayload()[Self.key])

        // A set to the state it already shows is not a pick.
        binding.wrappedValue = true
        XCTAssertNil(defaults.object(forKey: Self.key), "EDGE: setting the shown value again writes nothing")

        // A toggle to collapsed writes true (inverted), and goes out with the next settings push.
        binding.wrappedValue = false
        XCTAssertTrue(settings.ultraSponsorsCollapsed)
        XCTAssertEqual(settings.asProfilePayload()[Self.key], .bool(true))
        XCTAssertFalse(binding.wrappedValue, "reads collapsed")

        // And back: expanding is a pick too.
        binding.wrappedValue = true
        XCTAssertEqual(settings.asProfilePayload()[Self.key], .bool(false))
        XCTAssertTrue(binding.wrappedValue)
        XCTAssertTrue(local.value, "with settings, the local state is never touched")
    }

    /// Hosting the block (appear, layout, a second layout) writes nothing: not on appear, not from a default, not at creation.
    @MainActor
    func test_hostingTheBlock_writesNothing_andCollapsedIsShorterThanExpanded() {
        #if os(iOS)
        let (settings, defaults) = isolatedSettings()
        // In a window, so SwiftUI runs its appear pass: an `.onAppear` write would land here.
        let window = appear(UltraSponsorsSection(names: Self.fiveNames).environment(settings))
        withExtendedLifetime(window) {
            XCTAssertNil(defaults.object(forKey: Self.key), "appearing in a window never picks the setting")
        }
        let expanded = height(UltraSponsorsSection(names: Self.fiveNames).environment(settings))
        _ = height(UltraSponsorsSection(names: Self.fiveNames).environment(settings))
        XCTAssertNil(defaults.object(forKey: Self.key), "rendering the block never picks the setting")
        XCTAssertNil(settings.asProfilePayload()[Self.key], "and nothing is pushed over another device's choice")

        settings.ultraSponsorsCollapsed = true   // the listener picked collapsed (on another device, or here)
        let collapsed = height(UltraSponsorsSection(names: Self.fiveNames).environment(settings))
        XCTAssertGreaterThan(collapsed, 0, "collapsed still keeps the header on screen")
        XCTAssertLessThan(collapsed, expanded, "collapsed hides the names and the footnote")

        settings.ultraSponsorsCollapsed = false
        XCTAssertEqual(height(UltraSponsorsSection(names: Self.fiveNames).environment(settings)), expanded, "false is expanded")
        #endif
    }

    func test_theSection_hasNoWriterExceptItsBindingSetter() throws {
        let code = String(SourceScanning.masked(try source(Self.sectionPath)))
        XCTAssertEqual(Self.writes(in: code).count, 1, "exactly one assignment to the synced setting")
        XCTAssertTrue(Self.writesOnlyInsideASetter(code), "and it is in a `set:` closure, not on appear or at creation")
        for forbidden in [".onAppear", ".task", ".onChange", ".onReceive", "init("] {
            XCTAssertFalse(code.contains(forbidden), "the block must not contain `\(forbidden)`: nothing but a toggle may write")
        }
        // Controls: the scan can fail.
        XCTAssertFalse(Self.writesOnlyInsideASetter("x.onAppear { settings.ultraSponsorsCollapsed = true }"), "control: a write on appear")
        XCTAssertEqual(Self.writes(in: "a.ultraSponsorsCollapsed != b.ultraSponsorsCollapsed; a.ultraSponsorsCollapsed == x").count, 0,
                       "control: a comparison is not a write")
        XCTAssertTrue(Self.writesOnlyInsideASetter("Binding(get: { 1 }, set: { v in s.ultraSponsorsCollapsed = !v })"), "control: a setter")
    }

    /// Where the file assigns `ultraSponsorsCollapsed`: its indices in `code` (comments and strings blanked).
    private static func writes(in code: String) -> [Int] {
        let pattern = try? NSRegularExpression(pattern: #"ultraSponsorsCollapsed\s*=[^=]"#)
        return (pattern?.matches(in: code, range: NSRange(code.startIndex..., in: code)) ?? []).map(\.range.location)
    }

    /// True when every write sits after a `set:` and before the end of that closure's line group (a `set:` earlier in the text).
    private static func writesOnlyInsideASetter(_ code: String) -> Bool {
        let setters = code.ranges(of: "set:").map { code.distance(from: code.startIndex, to: $0.lowerBound) }
        let writes = writes(in: code)
        guard !writes.isEmpty else { return false }
        return writes.allSatisfy { write in setters.contains { $0 < write } }
    }

    // MARK: - VoiceOver

    func test_theBlock_headerIsAHeader_andTheNamesLineSpeaksAList() throws {
        let code = String(SourceScanning.masked(try source(Self.sectionPath))).filter { !$0.isWhitespace }
        XCTAssertTrue(code.contains(".accessibilityAddTraits(.isHeader)"), "the header carries the header trait")
        XCTAssertTrue(code.contains(".accessibilityLabel(UltraSponsorsLayout.spoken(names,locale:locale))"),
                      "the names line is read as the locale's list, not as the dotted line")
        XCTAssertTrue(code.contains("DisclosureGroup(isExpanded:"), "a disclosure supplies the expanded and collapsed state to VoiceOver")
        // Seen in a hosted snapshot: outside a List a disclosure's label draws in the accent colour, and the hierarchical `.primary`
        // style still draws it blue. The other headings of the results are the primary colour.
        XCTAssertTrue(code.contains(".foregroundStyle(Color.primary)"), "the header is the primary colour, not the accent")
        XCTAssertFalse(code.contains(".foregroundStyle(.primary)"), "`.primary` does not undo the disclosure's tint")
    }

    /// Seen in a hosted snapshot: a disclosure's label sits in a button, which centres multi-line text. German's collapsed heading
    /// ("Sponsoren, die in dieser Folge zu hören sind (5)") wraps at 402 pt with the "(5)" alone and centred on line 2, and the English
    /// one at accessibility1 was centred and inset. The label's own text takes the leading alignment and the full width, like the
    /// other headings of the results.
    func test_theBlock_headerWrapsLeadingAligned_andTakesTheFullWidth() throws {
        let text = SourceScanning.masked(try source(Self.sectionPath))
        let label = try XCTUnwrap(SourceScanning.indices(of: "label:", in: text).first, "the disclosure lost its label closure")
        let open = try XCTUnwrap(text[label...].firstIndex(of: "{"))
        let close = try XCTUnwrap(SourceScanning.matching(text, open: open))
        let code = String(text[open...close]).filter { !$0.isWhitespace }
        XCTAssertTrue(code.contains("UltraResultsCopy.sponsorsHeading"), "control: this is the heading's label")
        XCTAssertTrue(code.contains(".multilineTextAlignment(.leading)"), "a wrapped heading is leading-aligned, not centred by the button")
        XCTAssertTrue(code.contains(".frame(maxWidth:.infinity,alignment:.leading)"), "and takes the full width, so it is not inset")
    }

    // MARK: - The words

    func test_sponsorsCopy_isInTheCatalog_withFiveTranslations() throws {
        let data = try Data(contentsOf: SourceScanning.repoRoot().appendingPathComponent(Self.catalogPath))
        let root = try XCTUnwrap(try JSONSerialization.jsonObject(with: data) as? [String: Any])
        let strings = try XCTUnwrap(root["strings"] as? [String: Any])
        let forbidden = try NSRegularExpression(pattern: #"(?i)\b(skip|block|remov)"#)
        for key in Self.sponsorKeys {
            guard let entry = strings[key] as? [String: Any] else { XCTFail("\(key) is not in the catalog"); continue }
            let comment = (entry["comment"] as? String) ?? ""
            XCTAssertTrue(comment.localizedCaseInsensitiveContains("does not remove"),
                          "\(key): the translator comment says the app does not remove ads")
            let localizations = (entry["localizations"] as? [String: Any]) ?? [:]
            let counted = key.hasSuffix(".collapsed")
            // A language's string units: its one unit, or (the counted heading) one per plural form. `LocalizationPluralGuardTests` needs
            // plural rules for every counted string, so the heading has `one` and `other` in every language, with the same words: the
            // count governs no noun.
            func forms(_ language: String) -> [(name: String, unit: [String: Any])] {
                let localization = localizations[language] as? [String: Any]
                if let unit = localization?["stringUnit"] as? [String: Any] { return [("", unit)] }
                let plural = ((localization?["variations"] as? [String: Any])?["plural"] as? [String: Any]) ?? [:]
                return plural.keys.sorted().compactMap { name in
                    ((plural[name] as? [String: Any])?["stringUnit"] as? [String: Any]).map { (name, $0) }
                }
            }
            func values(_ language: String) -> [String] { forms(language).compactMap { $0.unit["value"] as? String } }
            let english = values("en").first ?? ""
            XCTAssertFalse(english.isEmpty, "\(key) has its English")
            XCTAssertEqual(forbidden.numberOfMatches(in: english, range: NSRange(english.startIndex..., in: english)), 0,
                           "\(key): the English never says ads are skipped, blocked or removed")
            for language in ["en", "de", "es", "fr", "it", "nl"] {
                XCTAssertEqual(forms(language).map(\.name), counted ? ["one", "other"] : [""],
                               "\(key) \(language): the counted heading has plural forms, the other copy has none")
                XCTAssertEqual(Set(values(language)).count, 1, "\(key) \(language): every plural form says the same words")
                for form in forms(language) {
                    if language != "en" {   // the English is the source: its single-unit rows are `new`, as Xcode extracts them
                        XCTAssertEqual(form.unit["state"] as? String, "translated", "\(key) \(language) \(form.name) is translated")
                    }
                    let text = form.unit["value"] as? String ?? ""
                    XCTAssertFalse(text.isEmpty, "\(key) \(language) \(form.name) has text")
                    XCTAssertEqual(text.contains("%lld"), counted, "\(key) \(language): the count is in the collapsed heading only")
                }
            }
        }
        let footnote = ((strings["ultra.results.sponsors.footnote"] as? [String: Any])?["comment"] as? String) ?? ""
        XCTAssertTrue(footnote.localizedCaseInsensitiveContains("different listeners"), "the footnote's comment says what 'ads can vary' means")
        XCTAssertTrue(UltraResultsCopy.sponsorsHeadingCollapsed(count: 5).contains("5"), "the count reaches the collapsed heading")
        for count in [1, 2, 5, 20] {   // the heading has plural forms: each one resolves, with the count in it
            let heading = UltraResultsCopy.sponsorsHeadingCollapsed(count: count)
            XCTAssertTrue(heading.contains("(\(count))"), "the count \(count) reaches the heading: \(heading)")
            XCTAssertFalse(heading.contains("%lld"), "the plural form resolved: \(heading)")
        }
        XCTAssertNotEqual(UltraResultsCopy.sponsorsHeadingCollapsed(count: 5), UltraResultsCopy.sponsorsHeading)
        XCTAssertFalse(UltraResultsCopy.sponsorsFootnote.isEmpty)
    }

    // MARK: - Where it is drawn

    /// The block is the summary section's last child: after the caveat and the summary's thumbs, so the thumbs do not seem to rate it.
    func test_summarySection_endsWithTheSponsors_afterTheThumbs() throws {
        let text = SourceScanning.masked(try source(Self.resultsPath))
        let declaration = try XCTUnwrap(SourceScanning.indices(of: "var summarySection", in: text).first, "the results view lost summarySection")
        let open = try XCTUnwrap(text[declaration...].firstIndex(of: "{"))
        let close = try XCTUnwrap(SourceScanning.matching(text, open: open))
        let body = Array(text[(open + 1)..<close])
        let stack = try XCTUnwrap(SourceScanning.indices(of: "VStack(", in: body).first, "summarySection lost its VStack")
        let stackOpen = try XCTUnwrap(body[stack...].firstIndex(of: "{"))
        let stackClose = try XCTUnwrap(SourceScanning.matching(body, open: stackOpen))
        let inner = Array(body[(stackOpen + 1)..<stackClose])

        let rating = try XCTUnwrap(SourceScanning.indices(of: "ratingRow(.summary", in: inner).first, "the summary's thumbs row is gone")
        let ratingEnd = try XCTUnwrap(SourceScanning.matching(inner, open: try XCTUnwrap(inner[rating...].firstIndex(of: "("))))
        let sponsors = SourceScanning.indices(of: "UltraSponsorsSection(", in: inner)
        XCTAssertEqual(sponsors.count, 1, "the summary section draws the sponsors once")
        let block = try XCTUnwrap(sponsors.first, "the sponsors block is not in summarySection's VStack")
        XCTAssertGreaterThan(block, rating, "the sponsors come after the summary's thumbs")
        guard block > ratingEnd else { return }   // out of order: reported above, and the slices below would trap
        XCTAssertTrue(String(inner[(ratingEnd + 1)..<block]).allSatisfy(\.isWhitespace), "directly after the thumbs row: nothing between")
        let blockEnd = try XCTUnwrap(SourceScanning.matching(inner, open: try XCTUnwrap(inner[block...].firstIndex(of: "("))))
        let tail = String(inner[(blockEnd + 1)...]).filter { !$0.isWhitespace }
        XCTAssertNotNil(tail.range(of: #"^(\.[A-Za-z]+\([^()]*\))*$"#, options: .regularExpression),
                        "only modifiers follow the block, then the stack closes: it is the last child (found `\(tail)`)")
        XCTAssertEqual(tail, ".padding(.top,8)", "the block sits 8 pt below the thumbs; `.equatable()` would leave a gap when it is empty")
        let call = String(inner[block...blockEnd]).filter { !$0.isWhitespace }
        XCTAssertEqual(call, "UltraSponsorsSection(names:UltraSponsorsLayout.names(result.sponsors))",
                       "the block gets the names, and only the names")
    }

    // MARK: - Measuring

    #if os(iOS)
    /// Hosts `view` in a visible window and lets SwiftUI run its appear and update passes (a bounded number of run loop turns, no
    /// waiting). Keep the window alive while looking at what the view did.
    @MainActor
    private func appear<V: View>(_ view: V, width: CGFloat = 320) -> UIWindow {
        let host = UIHostingController(rootView: view)
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: width, height: 600))
        window.rootViewController = host
        window.makeKeyAndVisible()
        host.view.layoutIfNeeded()
        for _ in 0..<20 { RunLoop.main.run(mode: .default, before: .distantPast) }
        return window
    }

    /// The height a view needs at `width`, hosted.
    @MainActor
    private func height<V: View>(_ view: V, width: CGFloat = 320) -> CGFloat {
        UIHostingController(rootView: view).sizeThatFits(in: CGSize(width: width, height: 10_000)).height
    }
    #endif
}
