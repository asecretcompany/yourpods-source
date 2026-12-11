// YourPodsMacTests/AppIntentsMacMetadataTests.swift
import XCTest
@testable import YourPods

/// Pins what the Mac build extracts for Siri and Shortcuts, as
/// `YourPodsTests/AppIntentsMetadataCharacterizationTests` does for iOS. Every action
/// must still appear with its title on the Mac too. The Mac target doesn't
/// compile `YourPodsWidgets/WidgetPlaybackIntents.swift`, so the three `Widget*` actions
/// must be absent.
///
/// The golden ships inside this test bundle. Mac-hosted tests run in the Mac app's process,
/// which may be sandboxed, so they never read the repo by `#filePath`.
///
/// If a change is intended: regenerate with
///   scripts/appintents_golden.py <built Mac YourPods.app> > YourPodsMacTests/Fixtures/AppIntentsActions.mac.golden.txt
/// and review the diff in the commit.
final class AppIntentsMacMetadataTests: XCTestCase {

    func test_extractedAppIntentsMetadataMatchesTheMacGolden() throws {
        let url = try XCTUnwrap(
            Bundle.main.url(forResource: "extract", withExtension: "actionsdata",
                            subdirectory: "Metadata.appintents"),
            "No App Intents metadata in the Mac host app — the extractor didn't run")
        let actual = try AppIntentsCanonicalLines.lines(from: Data(contentsOf: url))
        let goldenURL = try XCTUnwrap(
            Bundle(for: Self.self).url(forResource: "AppIntentsActions.mac.golden", withExtension: "txt"),
            "The Mac golden isn't in the test bundle — check it's in Copy Bundle Resources")
        let golden = try String(contentsOf: goldenURL, encoding: .utf8)
            .split(separator: "\n").map(String.init)
        XCTAssertGreaterThanOrEqual(actual.count, 40,
            "Only \(actual.count) lines — the extractor's output changed shape; fix the reader")
        XCTAssertFalse(actual.contains { $0.hasPrefix("action:Widget") },
            "The Mac app compiled a widget intent — WidgetPlaybackIntents.swift is iOS-only")
        XCTAssertEqual(actual, golden, """
            Mac App Intents metadata changed. If intended, regenerate the golden with \
            scripts/appintents_golden.py and review the diff.
            """)
    }
}
