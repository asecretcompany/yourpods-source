import XCTest
@testable import YourPods

/// TipKit's `#Rule(event) { $0.donations.count >= N }` accepts only an integer literal for `N` (spike C3), so a tip's
/// threshold is written twice: once in `TipThresholds`, once as that literal. This guard keeps them the same number, so
/// `TipThresholds` stays the one place a threshold is documented and changed.
///
/// Every rule over a `TipEventStore` event, and every line that reads donations, must have exactly the shape
/// `#Rule(TipEventStore.<event>) { $0.donations.count >= <literal> }`, name an event this table maps, and use that
/// event's constant. Anything else (`>`, a variable, another event source) is a violation, not a pass. One read outside
/// a rule is allowed, exactly as written: `TipKitDriver.live`'s `skipTapCount`, which reads only the skip event and hands
/// the count to `PerShowSkipTipEligibility`, where it is compared with `TipThresholds.skipTaps` itself, not a literal.
final class TipRuleThresholdGuardTests: XCTestCase {

    /// The driver's one donation read, whitespace-trimmed. Any other shape on a line is still a violation.
    static let driverDonationRead = "skipTapCount: { TipEventStore.skipButtonTapped.donations.count })"

    /// Each `TipEventStore` event and the `TipThresholds` constant a rule over it must use.
    static let thresholdByEvent: [String: Int] = [
        "skipButtonTapped": TipThresholds.skipTaps,
        "speedPicked": TipThresholds.speedPicks,
        "soundOptionToggled": TipThresholds.soundToggles,
        "sleepTimerStartedFromSheet": TipThresholds.sleepTimersStarted,
        "showPageVisited": TipThresholds.showPageVisits,
    ]

    /// One line per violation in `source`, which is already comment-masked. Every line that opens a rule over a
    /// `TipEventStore` event, or reads donations at all, must hold only rules of the exact shape.
    static func violations(in source: String, file: String) -> [String] {
        let rule = /#Rule\(TipEventStore\.(\w+)\)\s*\{\s*\$0\.donations\.count\s*>=\s*(\d+)\s*\}/
        return source.components(separatedBy: "\n").enumerated().flatMap { index, line -> [String] in
            let opened = line.components(separatedBy: "#Rule(TipEventStore.").count - 1
            guard opened > 0 || line.contains(".donations") || line.contains("donatedWithin") else { return [] }
            if opened == 0, line.trimmingCharacters(in: .whitespaces) == driverDonationRead { return [] }
            let at = "\(file):\(index + 1)"
            let matches = line.matches(of: rule)
            guard opened > 0, matches.count == opened else {
                return ["\(at): a donation rule not in the form `#Rule(TipEventStore.x) { $0.donations.count >= N }`"]
            }
            return matches.compactMap { match in
                let event = String(match.1)
                guard let expected = thresholdByEvent[event] else { return "\(at): `\(event)` has no TipThresholds constant here" }
                guard Int(match.2) == expected else { return "\(at): `\(event)` uses \(match.2), TipThresholds says \(expected)" }
                return nil
            }
        }
    }

    func test_scanner_flagsEveryShapeButTheMatchingLiteral() {
        let rows: [(String, Int)] = [
            ("#Rule(TipEventStore.skipButtonTapped) { $0.donations.count >= 3 }", 0),
            ("var tipRules: [Rule] { #Rule(TipEventStore.showPageVisited) { $0.donations.count >= 2 } }", 0),
            ("#Rule(TipEventStore.skipButtonTapped) { $0.donations.count >= 2 }", 1),     // drifted from the constant
            ("#Rule(TipEventStore.skipButtonTapped) { $0.donations.count > 2 }", 1),      // same count, other form
            ("#Rule(TipEventStore.skipButtonTapped) { $0.donations.count >= n }", 1),     // not a literal
            ("#Rule(TipEventStore.notAnEvent) { $0.donations.count >= 1 }", 1),           // unmapped event
            ("#Rule(Self.tapped) { $0.donations.count >= 3 }", 1),                        // another event source
            ("#Rule(TipEventStore.skipButtonTapped) { $0.donations.filter { _ in true }.count >= 3 }", 1),
            ("#Rule(TipEventStore.skipButtonTapped) { $0.donatedWithin(.days(1)).count >= 3 }", 1),
            ("#Rule(TipEventStore.skipButtonTapped) {", 1),                                // a rule split across lines
            ("let tapped = 0", 0),
            ("            skipTapCount: { TipEventStore.skipButtonTapped.donations.count })", 0),  // the driver's read
            ("skipTapCount: { TipEventStore.speedPicked.donations.count })", 1),                    // another event
            ("donationCount: { event in TipEventStore.event(for: event).donations.count })", 1),   // any event
            ("let n = TipEventStore.skipButtonTapped.donations.count", 1),                  // any other read
        ]
        for (line, expected) in rows {
            XCTAssertEqual(Self.violations(in: line, file: "F").count, expected, line)
        }
    }

    func test_everyEventHasAThreshold() {
        let events: [TipEvent] = [.skipButtonTapped, .speedPicked, .soundOptionToggled, .sleepTimerStartedFromSheet, .showPageVisited]
        XCTAssertEqual(Set(events.map { TipEventStore.event(for: $0).id.replacingOccurrences(of: "tips.event.", with: "") }),
                       Set(Self.thresholdByEvent.keys))
    }

    /// A tip that counts an event in a `#Rule` declares it in `countedEvents`: `TipsCenter.record` stops donating an event
    /// once every tip declaring it has retired, so a missing declaration would starve the tip of its donations.
    func test_everyRuleEvent_isDeclaredInTheTipsCountedEvents() throws {
        let sources = try SourceScanning.swiftSources(under: ["YourPods/YourPods/Tips"])
        var missing: [String] = []
        var rules = 0
        for (path, text) in sources {
            let masked = String(SourceScanning.masked(text))
            let events = masked.matches(of: /#Rule\(TipEventStore\.(\w+)\)/).map { String($0.1) }
            guard !events.isEmpty else { continue }
            rules += events.count
            let declared = masked.firstMatch(of: /static var countedEvents: Set<TipEvent> \{([^}]*)\}/).map { String($0.1) } ?? ""
            for event in events where !declared.contains(".\(event)") { missing.append("\(path): .\(event)") }
        }
        XCTAssertEqual(rules, Self.thresholdByEvent.count, "premise: one event rule per counted event")
        XCTAssertEqual(missing, [])
    }

    func test_appRuleLiterals_matchTipThresholds() throws {
        let sources = try SourceScanning.swiftSources(under: ["YourPods/YourPods"])
        XCTAssertTrue(sources.contains { $0.path.hasSuffix("Tips/YourPodsTip.swift") }, "the guard is misrooted")
        var found: [String] = []
        var rules = 0
        for (path, text) in sources {
            let masked = String(SourceScanning.masked(text))
            found += Self.violations(in: masked, file: path)
            rules += masked.components(separatedBy: "#Rule(TipEventStore.").count - 1
        }
        XCTAssertGreaterThan(rules, 0, "no app tip has an event rule, so this guard checks nothing")
        XCTAssertTrue(found.isEmpty, found.joined(separator: "\n"))
    }
}
