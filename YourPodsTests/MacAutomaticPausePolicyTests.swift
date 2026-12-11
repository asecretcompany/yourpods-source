import XCTest
@testable import YourPods

final class MacAutomaticPausePolicyTests: XCTestCase {
    func test_routeMatrix() {
        let kinds: [MacOutputKind] = [.headphones, .bluetooth, .builtInSpeakers, .other, .unknown]
        for old in kinds { for new in kinds {
            XCTAssertEqual(MacAutomaticPausePolicy.shouldPause(old: old, new: new),
                           [.headphones, .bluetooth].contains(old) && new == .builtInSpeakers)
        } }
    }
    func test_callsPreferenceDefaultAndDisable() {
        XCTAssertTrue(MacAutomaticPausePolicy.callsEnabled(persisted: nil))
        XCTAssertTrue(MacAutomaticPausePolicy.callsEnabled(persisted: true))
        XCTAssertFalse(MacAutomaticPausePolicy.callsEnabled(persisted: false))
    }
    func test_inputActivationPausesIntendedPlayback() {
        for (feed, guid, intended, expected) in [("feed", "guid", true, MacPauseAction.pauseForInput),
                                                 ("feed", "guid", false, .none), (nil, "guid", true, .none),
                                                 ("feed", nil, true, .none)] as [(String?, String?, Bool, MacPauseAction)] {
            var policy = MacAutomaticPausePolicy()
            XCTAssertEqual(policy.inputChanged(.init(deviceID: 1, generation: 1, running: true, monitoringHealthy: true),
                           playback: .init(podcastUrl: feed, guid: guid, intendsPlayback: intended, commandRevision: 0)), expected)
        }
    }
    func test_inputEndResumesOnlyOwnedUnchangedPlayback() {
        var policy = MacAutomaticPausePolicy()
        var playback = MacPausePlaybackSnapshot(podcastUrl: "feed", guid: "guid", intendsPlayback: true, commandRevision: 0)
        let input = MacPauseInputSnapshot(deviceID: 1, generation: 1, running: true, monitoringHealthy: true)
        XCTAssertEqual(policy.inputChanged(input, playback: playback), .pauseForInput)
        playback.intendsPlayback = false; playback.commandRevision = 1
        policy.didPauseForInput(playback: playback)
        var ended = input; ended.running = false
        XCTAssertEqual(policy.inputChanged(ended, playback: playback), .resume)
        XCTAssertEqual(policy.inputChanged(ended, playback: playback), .none)
    }
}
