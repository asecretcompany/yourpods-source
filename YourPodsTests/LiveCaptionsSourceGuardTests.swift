import Foundation
import XCTest

// iOS-hosted source guards only. Promote after the actual window exists, not with initial RED scaffolds.
final class LiveCaptionsSourceGuardTests: XCTestCase {
    func test_captionCodeAddsNoClockOrAutomaticAccessibilityAnnouncements() throws {
        let paths = ["Mac/Transcription/LiveCaptionsProjection.swift", "Mac/Transcription/LiveCaptionsWindow.swift"]
        let forbidden = ["Timer(", "Timer.", "TimelineView(", "Task.sleep", "Thread.sleep", "addPeriodicTimeObserver",
                         "NSAccessibility.post", "UIAccessibility.post", "accessibilityLiveRegion", "AVPlayer(", "AVQueuePlayer("]
        for path in paths {
            let source = try readSource(path)
            for token in forbidden { XCTAssertFalse(source.contains(token), "\(path) introduces \(token)") }
        }
    }

    func test_readerActuallyDelegatesToIndexedTimeline() throws {
        let source = try readSource("Views/Components/TranscriptListSheet.swift")
        let compact = source.filter { !$0.isWhitespace }
        XCTAssertTrue(compact.contains("TranscriptTimeline.currentIndex(in:items,at:position)"),
                      "Free reader must call the same indexed boundary implementation as captions")
    }

    func test_windowIsFloatingAndUsesExistingP5CaptionsContext() throws {
        let appSource = try readSource("YourPodsApp.swift")
        let app = appSource.filter { !$0.isWhitespace }
        let window = try readSource("Mac/Transcription/LiveCaptionsWindow.swift")
        XCTAssertTrue(app.contains("id:\"live-captions\""))
        XCTAssertTrue(app.contains(".windowLevel(.floating)"))
        XCTAssertTrue(app.contains(".macUnlockSheet(context:.liveCaptionsWindow,"))
        XCTAssertTrue(window.contains("Current caption"))
        XCTAssertFalse(window.contains("MacUnlockPresenter()"), "The utility may not create a second purchase owner")
        let marker = try XCTUnwrap(appSource.range(of: "id: \"live-captions\") {"))
        let sceneEnd = try XCTUnwrap(appSource.range(of: ".windowLevel(.floating)", range: marker.upperBound..<appSource.endIndex))
        let scene = String(appSource[marker.upperBound..<sceneEnd.upperBound])
        for owner in ["LiveCaptionsWindow(composition: macTranscriptComposition)", ".environment(audioManager)",
                      ".environment(playerManager)", ".environment(downloadManager)", ".environment(macFeatureGate)",
                      ".environment(macUnlockPresenter)", ".environment(\\.transcriptPresentation, transcriptPresentation)",
                      ".environment(\\.transcriptGenerator, transcriptPresentation?.transcriptGenerator)",
                      ".environment(\\.transcriptTools, macCaptionsTranscriptTools)",
                      ".macUnlockSheet(context: .liveCaptionsWindow, presenter: macUnlockPresenter, purchases: macUnlockPurchases, entitlements: entitlementStore)"] {
            XCTAssertTrue(scene.contains(owner), "captions scene missing explicit shared owner \(owner)")
        }
        for consumption in ["tools?.macUnlockRevision", "composition.localFiles", "files.record(for:",
                            "let before = await files.revision", "let after = await files.revision",
                            "composition.checkedInputSource(for: episode, currentItem: audio.currentItem)",
                            "composition.transcriptGenerator?.transcriptRevision", "composition.publisherIndexer?.transcriptRevision",
                            "downloads.settledSourceRevision", ".onDisappear", "controller?.invalidate()"] {
            XCTAssertTrue(window.contains(consumption), "captions must consume existing source/lifetime authority: \(consumption)")
        }
        for prohibited in ["fetchTranscript(", "recordOpenedPublisher(", "indexVerifiedDownload(", "try?",
                           "savedRecord(for:", ".generate(", ".readiness(", ".exportRecord", "macPlaybackCommandRevision",
                           "TranscriptLocalFileStore(", "MacTranscriptUIComposition(", "VerifiedLocalAudioSnapshot(", "descriptor(for:"] {
            XCTAssertFalse(window.contains(prohibited), "captions opening may only read saved records: \(prohibited)")
        }
        for handler in [".onChange(of: audioManager.currentPosition)", ".onChange(of: audioManager.isPlaying)",
                        ".onChange(of: audioManager.playbackRate)"] {
            XCTAssertTrue(window.contains(handler + " { _, _ in projectClock() }"),
                          "clock events must only project retained timing: \(handler)")
        }
        XCTAssertTrue(window.contains(".accessibilityElement(children: .combine)"))
        XCTAssertTrue(window.contains(".focusable()"))
    }

    private func readSource(_ path: String) throws -> String {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        return try String(contentsOf: root.appendingPathComponent("YourPods/YourPods/" + path), encoding: .utf8)
    }
}
