import XCTest

final class MacAutomaticPauseWiringGuardTests: XCTestCase {
    private var root: URL { URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent() }
    private func read(_ path: String) throws -> String { try String(contentsOf: root.appendingPathComponent(path), encoding: .utf8) }
    private func prefix(_ source: String, _ signature: String) -> String {
        guard let range = source.range(of: signature) else { return "" }
        // `play()` carries the failed-restore condition and the deferred-Play mark on its deferral line (audit 02.1).
        return String(source[range.upperBound...].prefix(signature == "func play() {" ? 300 : 230))
    }
    func test_canonicalCommandsInvalidateBeforeBranchesIncludingTerminalFailure() throws {
        let source = try read("YourPods/YourPods/Audio/AudioManager.swift")
        for signature in ["func play() {", "func pause() {", "func stop() {", "func seek(to seconds: TimeInterval) {",
                          "func adoptRemotePosition(_ seconds: TimeInterval, eventTime: Date?) {",
                          "func endSegmentSession(restoringParked: Bool = true) {", "func skipToPrevious() {", "func enterPlaybackFailedState() {"] {
            let body = prefix(source, signature)
            XCTAssertTrue(body.contains("recordMacPlaybackCommand()"), signature)
            XCTAssertFalse(body.contains("#if os(macOS)"), signature)
        }
        // Agent Next can be rejected or an ordinary Next deferred before it reaches the native command fence.
        let skip = try XCTUnwrap(source.range(of: "func skipToNext(autoPlay: Bool = true, intent: AdvanceIntent = .finished,\n"
            + "                    authorization: AgentCommandAuthorization? = nil) -> Task<Void, Never>? {\n"))
        XCTAssertTrue(source[skip.upperBound...].hasPrefix(
            "        guard authorization?.isCurrent != false,\n"
            + "              authorization == nil || queueRestorationState == .ready else { return nil }\n"
            + "        if let deferred = deferPlaybackTransition({ $0.skipToNext(autoPlay: autoPlay, intent: intent) }) { return deferred }\n"
            + "        recordMacPlaybackCommand()\n"))
        let load = try XCTUnwrap(source.range(of: "func playEpisode(_ incomingItem:"))
        let body = String(source[load.upperBound...].prefix(850))
        // The command is recorded on every platform; only the snapshot the Mac-only `ownsLoad()` check compares against is wrapped, so the
        // iOS build has no unused-variable warning.
        XCTAssertTrue(body.contains("guard !Task.isCancelled, authorization?.isCurrent != false else { return }\n        recordMacPlaybackCommand()\n"
            + "        #if os(macOS)\n        let loadCommandRevision = macPlaybackCommandRevision\n        #endif\n"))
        // The verified-source load fence stays Mac-only: the policy is persisted on the queue item, so on iOS it would also
        // fence later ordinary loads of that episode (passage playback only).
        XCTAssertTrue(source.contains("@MainActor func ownsLoad() -> Bool {\n            #if os(macOS)\n"
            + "            if item.localAudioResolutionPolicy == .verifiedSource,\n"
            + "               macPlaybackCommandRevision != loadCommandRevision { return false }\n            #endif\n"))
        XCTAssertTrue(source.contains("private(set) var macPlaybackCommandRevision: UInt64 = 0"))
        XCTAssertEqual(source.components(separatedBy: "macPlaybackCommandRevision &+= 1").count, 2)
    }
    func test_hostFencePrecedesConstructionAndActionsUseCanonicalBridge() throws {
        let source = try read("YourPods/YourPods/Mac/MacAutomaticPause.swift")
        let fence = source.range(of: "guard shouldInstall(isTestHost: MacForegroundSync.isTestHost)")
        let construction = source.range(of: "observer: MacAudioDeviceObserver()")
        XCTAssertNotNil(fence); XCTAssertNotNil(construction)
        if let fence, let construction { XCTAssertLessThan(fence.lowerBound, construction.lowerBound) }
        XCTAssertTrue(source.contains("player.pause()")); XCTAssertTrue(source.contains("player.play()"))
        XCTAssertTrue(source.contains("audio.intendsPlayback")); XCTAssertTrue(source.contains("audio.macPlaybackCommandRevision"))
        XCTAssertTrue(source.contains("audio.currentItem?.podcastUrl")); XCTAssertTrue(source.contains("audio.currentItem?.id"))
        let delegate = try read("YourPods/YourPods/Mac/MacAppDelegate.swift")
        XCTAssertTrue(delegate.contains("MacAutomaticPause.install()")); XCTAssertTrue(delegate.contains("MacAutomaticPause.shutdown()"))
    }
    func test_preferenceDisableIsSynchronousAndLocal() throws {
        let settings = try read("YourPods/YourPods/State/SettingsManager.swift")
        XCTAssertTrue(settings.contains("var macPauseDuringCalls: Bool"))
        XCTAssertTrue(settings.contains("defaults.object(forKey: MacAutomaticPausePolicy.callsPreferenceKey) as? Bool"))
        XCTAssertTrue(settings.contains("access(keyPath: \\.macPauseDuringCalls)"))
        XCTAssertTrue(settings.contains("withMutation(keyPath: \\.macPauseDuringCalls)"))
        let sync = try XCTUnwrap(settings.range(of: "// MARK: - YourPods Pro: Profile Sync"))
        XCTAssertFalse(settings[sync.lowerBound...].contains("macPauseDuringCalls"))
        let view = try read("YourPods/YourPods/Views/SettingsView.swift")
        XCTAssertTrue(view.contains("settings.macPauseDuringCalls = newValue\n                            MacAutomaticPause.updateCallsEnabled(newValue)"))
        XCTAssertTrue(view.contains(".accessibilityHint(String(localized: \"mac.playback.pauseDuringCalls.explanation\""))
        for path in ["YourPods/YourPods/Networking/YourPodsProClient.swift", "YourPods/YourPods/Models/ProProfileSettings.swift",
                     "YourPods/YourPods/Services/Sync/ProSyncOrchestrator.swift"] {
            if FileManager.default.fileExists(atPath: root.appendingPathComponent(path).path) {
                XCTAssertFalse(try read(path).contains("macPauseDuringCalls"), path)
            }
        }
    }
    func test_newHostedFakesPassWriterScannerAndPositiveControlFails() throws {
        XCTAssertEqual(MacHostedTestsReadOnlyGuardTests.violations(in: "UserDefaults.standard.set(true, forKey: key)", file: "Control").count, 1)
        for path in ["YourPodsMacTests/MacAutomaticPauseTests.swift", "YourPodsMacTests/MacAudioDeviceObserverTests.swift"] {
            XCTAssertEqual(MacHostedTestsReadOnlyGuardTests.violations(in: try read(path), file: path), [], path)
        }
    }
}
