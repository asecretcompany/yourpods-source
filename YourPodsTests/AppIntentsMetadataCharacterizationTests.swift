// YourPodsTests/AppIntentsMetadataCharacterizationTests.swift
import XCTest

/// Pins what the build extracts for Siri and Shortcuts: every action's title,
/// description, openAppWhenRun and supportedModes, the entity display names, and the
/// App Shortcut phrases. Extraction runs at build time, and no other test reads it —
/// so a `static var` → `static let` sweep, or a changed attribute, could drop or rename
/// an action with every other test green. `openAppWhenRun` / `supportedModes` are also
/// the values the widget rule depends on.
///
/// If a change is intended: regenerate with
///   scripts/appintents_golden.py <built YourPods.app> > YourPodsTests/Fixtures/AppIntentsActions.golden.txt
/// and review the diff in the commit.
final class AppIntentsMetadataCharacterizationTests: XCTestCase {

    func test_appIntents_declareExplicitRuntimeModesWithLegacyForegroundCompatibility() throws {
        let repo = SourceScanning.repoRoot(from: #filePath)
        let intentRoot = "YourPods/YourPods/Services/Intents"
        let typesByFile: [(file: String, types: [String])] = [
            ("PlaybackIntents.swift", [
                "PlayQueueIntent", "ResumePlaybackIntent", "PausePodcastIntent", "StopPlaybackIntent",
                "SkipForwardIntent", "SkipBackwardIntent", "SkipToNextIntent", "WhatsPlayingIntent",
                "CancelSleepTimerIntent", "PlayPodcastIntent", "PlayLatestIntent", "SetPlaybackSpeedIntent",
                "SetSleepTimerIntent", "RestartEpisodeIntent", "NextChapterIntent", "PreviousChapterIntent",
                "ExtendSleepTimerIntent"
            ]),
            ("LibraryIntents.swift", [
                "CheckForNewEpisodesIntent", "DownloadQueueIntent", "DownloadLatestIntent",
                "MarkPlayedAndPlayNextIntent", "ClearQueueIntent"
            ]),
            ("GetterIntents.swift", [
                "GetCurrentEpisodeIntent", "GetQueueIntent", "GetPodcastsIntent", "WhatsNextIntent",
                "GetListeningStatsIntent"
            ]),
            ("ShareAndOpenIntents.swift", [
                "BookmarkMomentIntent", "GetShareLinkIntent", "ShareCurrentEpisodeIntent",
                "OpenPodcastIntent", "OpenQueueIntent", "ImportPodcastsIntent"
            ])
        ]
        let foregroundTypes = ["OpenPodcastIntent", "OpenQueueIntent", "ImportPodcastsIntent"]
        let expectedTypes = typesByFile.flatMap(\.types)
        XCTAssertEqual(expectedTypes.count, 33)
        let sources = try SourceScanning.swiftSources(under: [intentRoot], testFile: #filePath)
        let appCode = sources.map { String(SourceScanning.masked($0.text)) }.joined(separator: "\n")
        let declarations = try NSRegularExpression(pattern: #"struct\s+(\w+)\s*:\s*(?:AppIntent|AudioPlaybackIntent)\b"#)
        let matches = declarations.matches(in: appCode, range: NSRange(appCode.startIndex..., in: appCode))
        let actualTypes = matches.compactMap { match in
            Range(match.range(at: 1), in: appCode).map { String(appCode[$0]) }
        }
        XCTAssertEqual(actualTypes.filter { $0 != "PlayAudioIntent" }.sorted(), expectedTypes.sorted(),
            "Keep all 33 legacy actions and their runtime modes in step")
        XCTAssertEqual(actualTypes.filter { $0 == "PlayAudioIntent" }.count, 1,
            "The additive OS 27 audio action must appear exactly once")

        for (file, types) in typesByFile {
            let source = try String(contentsOf: repo.appendingPathComponent(intentRoot + "/" + file), encoding: .utf8)
            let code = SourceScanning.masked(source)
            for type in types {
                let start = try XCTUnwrap(SourceScanning.indices(of: "struct " + type + ":", in: code).first, type)
                let open = try XCTUnwrap(code[start...].firstIndex(of: "{"), type)
                let close = try XCTUnwrap(SourceScanning.matching(code, open: open), type)
                let body = String(code[open...close]).filter { !$0.isWhitespace }
                let mode = foregroundTypes.contains(type) ? ".foreground(.immediate)" : ".background"
                XCTAssertTrue(body.contains("@available(macOS26,iOS26,*)staticvarsupportedModes:IntentModes{[" + mode + "]}"),
                    "\(type) must explicitly declare its availability-guarded \(mode) runtime mode")
                XCTAssertFalse(body.contains("openAppWhenRun"), "\(type) must use the default or the deprecated compatibility extension")
            }
        }

        let schemaSource = try String(contentsOf: repo.appendingPathComponent(
            intentRoot + "/PlaybackIntents.swift"), encoding: .utf8)
        let schemaCode = SourceScanning.masked(schemaSource)
        let schemaStart = try XCTUnwrap(SourceScanning.indices(of: "struct PlayAudioIntent:", in: schemaCode).first)
        let schemaOpen = try XCTUnwrap(schemaCode[schemaStart...].firstIndex(of: "{"))
        let schemaClose = try XCTUnwrap(SourceScanning.matching(schemaCode, open: schemaOpen))
        let schemaBody = String(schemaCode[schemaOpen...schemaClose]).filter { !$0.isWhitespace }
        XCTAssertTrue(schemaBody.contains("@available(macOS27,iOS27,*)staticvarsupportedModes:IntentModes{[.background]}"),
            "The new OS 27 audio action must keep background playback")

        let falseDeclaration = try NSRegularExpression(pattern: #"static\s+(?:let|var)\s+openAppWhenRun\s*:\s*Bool\s*(?:=\s*false|\{\s*false\s*\})"#)
        XCTAssertEqual(falseDeclaration.numberOfMatches(in: appCode, range: NSRange(appCode.startIndex..., in: appCode)), 0,
            "Explicit false declarations belong only to the three widget actions")
        let compactCode = appCode.filter { !$0.isWhitespace }
        for type in foregroundTypes {
            XCTAssertTrue(compactCode.contains("@available(*,deprecated)extension" + type + "{staticvaropenAppWhenRun:Bool{true}}"),
                "\(type) must retain foreground dispatch on iOS 18–25 in the deprecated compatibility extension")
        }
        let widgetURL = repo.appendingPathComponent("YourPodsWidgets/WidgetPlaybackIntents.swift")
        let widgetCode = String(SourceScanning.masked(try String(contentsOf: widgetURL, encoding: .utf8)))
        XCTAssertEqual(falseDeclaration.numberOfMatches(in: widgetCode, range: NSRange(widgetCode.startIndex..., in: widgetCode)), 3)
        XCTAssertEqual(widgetCode.components(separatedBy: "supportedModes: IntentModes { [.background] }").count - 1, 3)
        XCTAssertFalse(widgetCode.contains(".foreground"))
    }

    func test_extractedAppIntentsMetadataMatchesTheGolden() throws {
        let url = try XCTUnwrap(
            Bundle.main.url(forResource: "extract", withExtension: "actionsdata",
                            subdirectory: "Metadata.appintents"),
            "No App Intents metadata in the host app — the extractor didn't run")
        let actual = try AppIntentsCanonicalLines.lines(from: Data(contentsOf: url))
        let goldenURL = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .appendingPathComponent("Fixtures/AppIntentsActions.golden.txt")
        let golden = try String(contentsOf: goldenURL, encoding: .utf8)
            .split(separator: "\n").map(String.init)
        XCTAssertGreaterThanOrEqual(actual.count, 40,
            "Only \(actual.count) lines — the extractor's output changed shape; fix the reader")
        XCTAssertEqual(actual, golden, """
            App Intents metadata changed. If intended, regenerate the golden with \
            scripts/appintents_golden.py and review the diff.
            """)
    }
}
