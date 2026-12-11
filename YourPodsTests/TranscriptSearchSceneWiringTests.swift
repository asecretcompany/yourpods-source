import XCTest
import SwiftUI
@testable import YourPods

/// Structural guards for actual registered scene/dependency boundaries; runtime ownership is
/// exercised in value-only Mac tests and native window/accessibility acceptance remains separate.
final class TranscriptSearchSceneWiringTests: XCTestCase {
    func test_optionalToolsAreAbsentWithoutMacSceneInjection() {
        XCTAssertNil(EnvironmentValues().transcriptTools)
    }

    func test_searchWindowReceivesExplicitSharedOwnersAndMatchingPurchaseSheet() throws {
        let source = try read("YourPods/YourPods/YourPodsApp.swift")
        let scene = try Self.scene(in: source, marker: "Window(\"Transcript Search\", id: \"transcript-search\")")
        for owner in ["macTranscriptComposition", "downloadManager.sourceMetadataStore", "episodeResolver",
                      ".environment(audioManager)", ".environment(playerManager)", ".environment(macFeatureGate)",
                      ".environment(macUnlockPresenter)", ".environment(\\.transcriptTools,"] {
            XCTAssertTrue(scene.contains(owner), "search scene missing explicit \(owner)")
        }
        XCTAssertTrue(scene.contains(".macUnlockSheet(context: .transcriptSearchWindow, presenter: macUnlockPresenter, purchases: macUnlockPurchases, entitlements: entitlementStore)"))
        XCTAssertFalse(scene.contains("MacUnlockPresenter()"), "the utility must consume the app's presentation owner")
        XCTAssertFalse(scene.contains("MacUnlockPurchaseService("), "the utility must consume the existing purchase service")
    }

    func test_editFindRetainsLibraryActionAndTranscriptSearchHasItsOwnCommand() throws {
        let commands = try read("YourPods/YourPods/Mac/MacCommands.swift")
        XCTAssertTrue(commands.contains("Button(\"Find\") { navigation.requestLibrarySearch() }"))
        XCTAssertTrue(commands.contains("openTranscriptSearch()"))
        XCTAssertTrue(commands.contains("Transcript Search"))
        XCTAssertTrue(commands.contains(".keyboardShortcut(\"f\", modifiers: [.command, .shift])"))
    }

    func test_sharedReaderUsesOptionalToolsAndCurrentProofWithoutClockSourceWork() throws {
        let reader = try read("YourPods/YourPods/Views/Components/TranscriptListSheet.swift")
        XCTAssertTrue(reader.contains("@Environment(\\.transcriptTools)"))
        XCTAssertTrue(reader.contains("openTranscriptSearch()"))
        XCTAssertTrue(reader.contains("access.tapAction("), "ordinary generated seeks must compare captured provenance (tapAction ends in canSeek)")
        let policy = try read("YourPods/YourPods/Services/TranscriptReaderTimingPolicy.swift")
        XCTAssertTrue(policy.contains("? .seek : .none") && policy.contains("canSeek(cue: cue, source: source"),
                      "tapAction's seek branch is still canSeek's provenance rule")
        XCTAssertTrue(reader.contains("checkedInputSource("), "reader consumes current in-memory proof")
        XCTAssertTrue(reader.contains("currentItem: playerManager.audioManager.currentItem"),
                      "reader proof must describe the actual playing item, not a matching download")
        let composition = try read("YourPods/YourPods/Services/Transcription/MacTranscriptUIComposition.swift")
        let helper = try XCTUnwrap(composition.range(of: "func checkedInputSource("),
                                  "shared presentation must supply the actual-playing source helper")
        let proofBody = try Self.bracedBody(in: String(composition[helper.upperBound...]))
        for exactSource in ["currentItem.id == episode.id.guid", "currentItem.podcastUrl == episode.id.feedURL",
                            "currentItem.audioUrl == episode.audioURL", "currentItem.localFileUrl != nil",
                            "currentItem.localFileUrl == checkedSources.resolve(currentItem)",
                            "checkedSources.identity(for: episode)"] {
            XCTAssertTrue(proofBody.contains(exactSource), "actual-playing proof missing \(exactSource)")
        }
        for sourceWork in ["await ", "savedRecord(", "verifiedIdentity(", "resourceValues(", "fetchTranscript("] {
            XCTAssertFalse(proofBody.contains(sourceWork), "source proof must only inspect the current item and checked cache: \(sourceWork)")
        }
        let currentPositionHandlers = reader.components(separatedBy: ".onChange(of: currentPosition)").dropFirst()
        for handler in currentPositionHandlers {
            let firstBlock = try Self.bracedBody(in: handler)
            for sourceWork in [".load(", "savedRecord(", "verifiedIdentity(", "resourceValues(", "fetchTranscript("] {
                XCTAssertFalse(firstBlock.contains(sourceWork), "playback ticks must project in-memory text only: \(sourceWork)")
            }
        }
    }

    func test_productionPlayAdapterUsesReviewedFencedCanonicalPathAndExistingCommandAuthority() throws {
        let scene = try read("YourPods/YourPods/Views/Transcription/TranscriptLibrarySearchView.swift")
        XCTAssertTrue(scene.contains("activateSnapshotAtWithFence:"))
        XCTAssertTrue(scene.contains("requiringCurrentRequest:"))
        XCTAssertTrue(scene.contains("playTranscriptResult("))
        XCTAssertTrue(scene.contains("macPlaybackCommandRevision"))
        XCTAssertTrue(scene.contains("checkedInputIdentity: { checkedSources.identity(for: $0) }"),
                      "production deferred activation must recheck the same synchronous proof as the engine")
        XCTAssertTrue(scene.contains("isSourceSettled: downloadManager.sourcesAreSettled"),
                      "production context must use the existing download owner's settlement predicate")
        XCTAssertFalse(scene.contains("AVPlayer("))
        XCTAssertFalse(scene.contains("playEpisode("))
        for key in ["a11y.transcript.search.query", "a11y.transcript.search.result", "a11y.transcript.search.passage", "a11y.transcript.search.play"] {
            XCTAssertTrue(scene.contains(key), "missing accessible search interaction \(key)")
        }
        XCTAssertTrue(scene.contains(".onDisappear"))
        XCTAssertTrue(scene.contains("NSLocale.currentLocaleDidChangeNotification"))
    }

    private func read(_ path: String) throws -> String {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        return try String(contentsOf: root.appendingPathComponent(path), encoding: .utf8)
    }

    private static func scene(in source: String, marker: String) throws -> String {
        let opening = try XCTUnwrap(source.range(of: marker), "named transcript utility scene must be registered")
        return try bracedBody(in: String(source[opening.upperBound...]))
    }
    private static func bracedBody(in source: String) throws -> String {
        let start = try XCTUnwrap(source.firstIndex(of: "{"))
        var depth = 0
        for index in source[start...].indices {
            if source[index] == "{" { depth += 1 }
            if source[index] == "}" {
                depth -= 1
                if depth == 0 { return String(source[start...index]) }
            }
        }
        XCTFail("source has no complete boundary")
        return ""
    }
}
