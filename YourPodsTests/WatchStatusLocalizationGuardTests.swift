import XCTest
@testable import YourPods

/// The watch status line and the queue row's spoken state must come from the watch catalog.
final class WatchStatusLocalizationGuardTests: XCTestCase {
    private let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()

    func test_watchStatusProducers_holdNoEnglishLiterals() throws {
        let scans: [(file: String, scope: String?)] = [
            ("YourPodsWatch/WatchAudioManager.swift", nil),             // whole file
            ("YourPodsWatch/PlayerView.swift", "statusTextForIdle"),
            ("YourPodsWatch/ContentView.swift", "queueStatusDescription"),
        ]
        let literal = try NSRegularExpression(
            pattern: #"(statusText\s*=|statusText:\s*String\s*=|newStatus\s*=|let message\s*=|return|\?)\s*"[A-Za-z]"#)
        var offenders: [String] = []
        for scan in scans {
            let source = try String(contentsOf: root.appendingPathComponent(scan.file), encoding: .utf8)
            let text = try scan.scope.map { try XCTUnwrap(MainActorLibraryTraversalGuardTests.functionBody(named: $0, in: source), $0) } ?? source
            for line in text.components(separatedBy: "\n") {
                let trimmed = line.trimmingCharacters(in: .whitespaces)
                guard !trimmed.hasPrefix("//"), !line.contains("logger."), !line.contains("Logger("),
                      !line.contains("String(localized:") else { continue }
                if literal.firstMatch(in: line, range: NSRange(line.startIndex..., in: line)) != nil {
                    offenders.append("\(scan.file): \(trimmed)")
                }
            }
        }
        XCTAssertEqual(offenders, [], "these status values ship in English in all five languages")
    }
}
