import XCTest
@testable import YourPods

/// The plan line of the Ultra pane of Settings: how Ultra is billed, when it renews or ends, and where it is managed.
/// `UltraPlanCopy` is the words, `UltraPlanLine` draws them for `UltraOfferState.plan` and nothing else.
///
/// The Mac compiles the view, and `manageSubscriptionsSheet` and StoreKit's sheet are iOS only: the source scans at the end hold every
/// platform-specific line behind `#if os(iOS)`, since the Mac gate cannot run from a worktree.
final class UltraPlanLineCopyTests: XCTestCase {

    /// 2027-01-15 08:00 UTC.
    private let renewal = Date(timeIntervalSince1970: 1_800_000_000)
    private let english = Locale(identifier: "en_US")

    private let appStore = "ultra.plan.appStore"
    private let web = "ultra.plan.web"
    private let renews = "ultra.plan.renews"
    private let ends = "ultra.plan.ends"
    private let paymentProblem = "ultra.plan.paymentProblem"
    private let manage = "ultra.plan.manage"

    // MARK: - The words

    func test_planCopy_table() {
        let date = renewal
        let rows: [(place: UltraBillingPlace, date: UltraPlanDate, keys: [String])] = [
            (.appStore, .renews(date), [appStore, renews]),
            (.appStore, .ends(date), [appStore, ends]),
            (.appStore, .paymentProblem, [appStore, paymentProblem]),
            (.appStore, .none, [appStore]),
            (.web, .renews(date), [web, renews]),
            (.web, .ends(date), [web, ends]),
            (.web, .paymentProblem, [web, paymentProblem]),
            (.web, .none, [web]),
            // `.unknown` draws no billing line: the app does not say how it is billed when it does not know.
            (.unknown, .renews(date), [renews]),
            (.unknown, .ends(date), [ends]),
            (.unknown, .paymentProblem, [paymentProblem]),
            (.unknown, .none, []),
        ]
        for row in rows {
            let lines = UltraPlanCopy.lines(place: row.place, date: row.date, locale: english, timeZone: .gmt)
            XCTAssertEqual(lines.map(\.key), row.keys, "\(row.place) + \(row.date)")
        }
    }

    func test_theManageButton_hasItsKey() {
        XCTAssertEqual(UltraPlanCopy.manage.key, manage)
    }

    /// The date is written long, with the month named, in the listener's locale and time zone (`Date.FormatStyle(date: .long, time: .omitted)`).
    func test_theDate_isWrittenLong_inTheLocaleAndTimeZoneItIsGiven() {
        let late = Date(timeIntervalSince1970: 1_800_000_000 + 16 * 3600)   // 2027-01-16 00:00 UTC, still the 15th in Los Angeles
        let rows: [(name: String, date: UltraPlanDate, locale: String, zone: TimeZone, line: String, contains: String)] = [
            ("renews, English", .renews(renewal), "en_US", .gmt, "Renews on January 15, 2027", ""),
            ("ends, English", .ends(renewal), "en_US", .gmt, "Ends on January 15, 2027", ""),
            ("the zone decides the day", .renews(late), "en_US", TimeZone(identifier: "America/Los_Angeles") ?? .gmt,
             "Renews on January 15, 2027", ""),
            ("the locale writes the date", .renews(renewal), "de_DE", .gmt, "", "15. Januar 2027"),
        ]
        for row in rows {
            let lines = UltraPlanCopy.lines(place: .unknown, date: row.date, locale: Locale(identifier: row.locale), timeZone: row.zone)
            XCTAssertEqual(lines.count, 1, row.name)
            guard let line = lines.first else { continue }
            let text = String(localized: line)
            if row.line.isEmpty {
                XCTAssertTrue(text.contains(row.contains), "\(row.name): \(text)")
            } else {
                XCTAssertEqual(text, row.line, row.name)
            }
        }
    }

    func test_theSpokenLabel_isTheLinesAsOneThought() {
        let date = renewal
        let rows: [(place: UltraBillingPlace, date: UltraPlanDate, label: String)] = [
            (.appStore, .renews(date), "Billed through the App Store. Renews on January 15, 2027"),
            (.web, .ends(date), "Billed on the web. Ends on January 15, 2027"),
            (.appStore, .paymentProblem, "Billed through the App Store. Payment problem"),
            (.appStore, .none, "Billed through the App Store"),
            (.unknown, .paymentProblem, "Payment problem"),
            (.unknown, .none, ""),
        ]
        for row in rows {
            XCTAssertEqual(UltraPlanCopy.accessibilityLabel(place: row.place, date: row.date, locale: english, timeZone: .gmt),
                           row.label, "\(row.place) + \(row.date)")
        }
    }

    // MARK: - The catalog

    private func catalogStrings() throws -> [String: Any] {
        let url = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("YourPods/YourPods/Localizable.xcstrings")
        let object = try JSONSerialization.jsonObject(with: Data(contentsOf: url))
        return try XCTUnwrap((object as? [String: Any])?["strings"] as? [String: Any])
    }

    private func value(_ key: String, _ locale: String, in strings: [String: Any]) -> String? {
        let entry = ((strings[key] as? [String: Any])?["localizations"] as? [String: Any])?[locale] as? [String: Any]
        return (entry?["stringUnit"] as? [String: Any])?["value"] as? String
    }

    /// Every key the code can return, and no other `ultra.plan.*` key, is in the catalog in English, German, Spanish, French, Italian and
    /// Dutch, and each translation keeps the English's format specifiers (a dropped `%@` is a crash in that language alone).
    func test_strings_existInSixLanguages() throws {
        let strings = try catalogStrings()
        let date = renewal
        var used = Set<String>([UltraPlanCopy.manage.key])
        for place in [UltraBillingPlace.appStore, .web, .unknown] {
            for planDate in [UltraPlanDate.renews(date), .ends(date), .paymentProblem, .none] {
                used.formUnion(UltraPlanCopy.lines(place: place, date: planDate).map(\.key))
            }
        }
        XCTAssertEqual(used, [appStore, web, renews, ends, paymentProblem, manage])
        XCTAssertEqual(Set(strings.keys.filter { $0.hasPrefix("ultra.plan.") }), used,
                       "an ultra.plan.* key the code never returns, or one the catalog lacks")

        let specifier = try NSRegularExpression(pattern: #"%(?:\d+\$)?[@dlsf]+"#)
        func specifiers(_ text: String) -> [String] {
            specifier.matches(in: text, range: NSRange(text.startIndex..., in: text)).compactMap {
                Range($0.range, in: text).map { String(text[$0]) }
            }
        }
        for key in used.sorted() {
            let english = try XCTUnwrap(value(key, "en", in: strings), "\(key): no English")
            XCTAssertFalse(english.isEmpty, "\(key): empty English")
            for locale in ["de", "es", "fr", "it", "nl"] {
                let text = value(key, locale, in: strings)
                XCTAssertFalse(text?.isEmpty ?? true, "\(key): no \(locale)")
                XCTAssertEqual(specifiers(text ?? ""), specifiers(english), "\(key) (\(locale)): format specifiers")
                let state = (((strings[key] as? [String: Any])?["localizations"] as? [String: Any])?[locale] as? [String: Any])
                    .flatMap { ($0["stringUnit"] as? [String: Any])?["state"] as? String }
                XCTAssertEqual(state, "translated", "\(key) (\(locale))")
            }
        }
        XCTAssertEqual(specifiers(value(renews, "en", in: strings) ?? ""), ["%@"], "the date is the one argument")
        XCTAssertEqual(specifiers(value(ends, "en", in: strings) ?? ""), ["%@"], "the date is the one argument")
    }

    // MARK: - The Mac compiles this view

    private func source(_ path: String) throws -> String {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        return try String(contentsOf: root.appendingPathComponent(path), encoding: .utf8)
    }

    /// The conditional-compilation conditions that enclose each line of `source` (comments and strings blanked, so prose cannot
    /// pass or fail a line). The `#else` branch of a condition reads as `!condition`.
    private func conditions(in source: String) -> [(line: String, enclosing: [String])] {
        var stack: [String] = []
        var out: [(String, [String])] = []
        for line in String(SourceScanning.masked(source)).split(separator: "\n", omittingEmptySubsequences: false) {
            let text = line.trimmingCharacters(in: .whitespaces)
            if text.hasPrefix("#if ") {
                stack.append(String(text.dropFirst(4)))
            } else if text == "#else", let last = stack.popLast() {
                stack.append("!" + last)
            } else if text == "#endif" {
                _ = stack.popLast()
            }
            out.append((text, stack))
        }
        return out
    }

    func test_theConditionScan_readsNestingAndElse() {
        let planted = """
        import SwiftUI
        #if os(iOS)
        import StoreKit
        #else
        let mac = 1
        #endif
        let both = 2
        """
        let rows = conditions(in: planted)
        XCTAssertEqual(rows.first { $0.line == "import StoreKit" }?.enclosing, ["os(iOS)"])
        XCTAssertEqual(rows.first { $0.line == "let mac = 1" }?.enclosing, ["!os(iOS)"])
        XCTAssertEqual(rows.first { $0.line == "let both = 2" }?.enclosing, [])
    }

    /// StoreKit's manage sheet exists on iOS alone: its import and its one use are compiled only there, so the Mac, which builds the same
    /// file, never sees them. Everything else in the file is plain SwiftUI.
    func test_theAppleSheetAndStoreKit_areCompiledOnlyOnIOS() throws {
        let rows = conditions(in: try source("YourPods/YourPods/Views/Ultra/UltraPlanLine.swift"))
        let platformLines = rows.filter { $0.line.contains("manageSubscriptionsSheet") || $0.line.hasPrefix("import StoreKit") }
        XCTAssertEqual(platformLines.count, 2, "the import and the one use of the sheet")
        for row in platformLines {
            XCTAssertTrue(row.enclosing.contains("os(iOS)"), "`\(row.line)` is outside #if os(iOS)")
        }
        for row in rows where row.line.contains("UIApplication") || row.line.contains("UIKit") {
            XCTAssertTrue(row.enclosing.contains("os(iOS)"), "`\(row.line)` is outside #if os(iOS)")
        }
    }

    // MARK: - Where it is placed

    func test_thePlanLine_isDrawnOnlyForAPlan_andReadsTheModelAsAnOptional() throws {
        let code = String(SourceScanning.masked(try source("YourPods/YourPods/Views/Ultra/UltraPlanLine.swift"))).filter { !$0.isWhitespace }
        XCTAssertTrue(code.contains("@Environment(UltraOfferModel.self)privatevaroffer:UltraOfferModel?"),
                      "the Mac's hidden-Settings sheet inherits no environment, and a required read of a missing object traps there")
        XCTAssertTrue(code.contains("case.plan(letplace,letdate,letmanage)=offer.state"), "the view reads the plan from the model's state")
        XCTAssertFalse(code.contains("isEnabled"), "the section's one call site is the gate, not this view")
    }

    func test_thePlanLine_sitsInTheAllowanceSection_andSettingsLoadsTheOfferOnce() throws {
        let section = String(SourceScanning.masked(try source("YourPods/YourPods/Views/Ultra/UltraAllowanceSettingsSection.swift")))
            .filter { !$0.isWhitespace }
        XCTAssertEqual(section.components(separatedBy: "UltraPlanLine()").count - 1, 1, "built once, in the section")

        let settings = String(SourceScanning.masked(try source("YourPods/YourPods/Views/SettingsView.swift"))).filter { !$0.isWhitespace }
        XCTAssertEqual(settings.components(separatedBy: "awaitultraOfferModel?.settingsAppeared()").count - 1, 1,
                       "Settings asks for the offer once, on its root and outside the Ultra flag: an account without Ultra needs it too")
        XCTAssertTrue(settings.contains("@Environment(UltraOfferModel.self)privatevarultraOfferModel:UltraOfferModel?"),
                      "read as an optional: the hidden-Settings sheet on the Mac injects none")
    }
}
