import XCTest
@testable import YourPods

@MainActor
private final class FakePauseDevices: MacAudioDeviceObserving {
    var output: (@MainActor (MacPauseOutputSnapshot) -> Void)?
    var input: (@MainActor (MacPauseInputSnapshot) -> Void)?
    var invalidate: (@MainActor () -> Void)?
    var stops = 0
    func start(onOutput: @escaping @MainActor (MacPauseOutputSnapshot) -> Void,
               onInput: @escaping @MainActor (MacPauseInputSnapshot) -> Void,
               onInvalidation: @escaping @MainActor () -> Void) {
        output = onOutput; input = onInput; invalidate = onInvalidation
    }
    func stop() { stops += 1 }
    func route(_ kind: MacOutputKind = .headphones, healthy: Bool = true, id: UInt32 = 2) {
        output?(.init(deviceID: id, dataSourceIDs: [kind == .headphones ? 1 : 2], kind: kind, monitoringHealthy: healthy))
    }
    func mic(_ running: Bool?, id: UInt32? = 1, generation: UInt64 = 1, healthy: Bool = true) {
        input?(.init(deviceID: id, generation: generation, running: running, monitoringHealthy: healthy))
    }
}
@MainActor
private final class FakePausePlayback {
    var value = MacPausePlaybackSnapshot(podcastUrl: "feed", guid: "guid", intendsPlayback: true, commandRevision: 0)
    var pauses = 0, plays = 0
    var pauseWorks = true
    var pauseChangesIdentity = false
    func pause() {
        pauses += 1; value.commandRevision += 1
        if pauseWorks { value.intendsPlayback = false }
        if pauseChangesIdentity { value.guid = "different" }
    }
    func play() { plays += 1; value.commandRevision += 1; value.intendsPlayback = true }
}
@MainActor
final class MacAutomaticPauseTests: XCTestCase {
    private func make(_ devices: FakePauseDevices, _ playback: FakePausePlayback) -> MacAutomaticPause {
        let controller = MacAutomaticPause(observer: devices, snapshot: { playback.value },
                                           pause: { playback.pause() }, play: { playback.play() }, callsEnabled: true)
        controller.start(); devices.route(); return controller
    }
    func test_fakeControllerCallsCanonicalActionsAndOwnsPostPauseRevision() {
        let devices = FakePauseDevices(), playback = FakePausePlayback(); let controller = make(devices, playback)
        devices.mic(true); XCTAssertEqual(playback.pauses, 1)
        devices.mic(false); devices.mic(false); XCTAssertEqual(playback.plays, 1)
        controller.stop()
    }
    func test_interveningCommandsCancelResume() {
        for command in ["play", "pause", "stop", "reload", "seek", "adopt", "terminal", "feed", "route", "disable", "shutdown"] {
            let devices = FakePauseDevices(), playback = FakePausePlayback(); let controller = make(devices, playback)
            devices.mic(true)
            switch command {
            case "feed": playback.value.podcastUrl = "different"
            case "route": devices.invalidate?()
            case "disable": controller.setCallsEnabled(false); controller.setCallsEnabled(true)
            case "shutdown": controller.stop()
            default: playback.value.commandRevision += 1
            }
            devices.mic(false); XCTAssertEqual(playback.plays, 0, command); controller.stop()
        }
    }
    func test_routeLossDuringCallPausePreventsSpeakerResume() {
        let devices = FakePauseDevices(), playback = FakePausePlayback(); let controller = make(devices, playback)
        devices.mic(true); devices.route(.builtInSpeakers); devices.mic(false)
        XCTAssertEqual(playback.plays, 0); XCTAssertEqual(playback.pauses, 1); controller.stop()
    }
    func test_outputReadFailureClearsRouteBaseline() {
        let devices = FakePauseDevices(), playback = FakePausePlayback(); let controller = make(devices, playback)
        devices.route(.unknown, healthy: false); devices.route(.builtInSpeakers)
        XCTAssertEqual(playback.pauses, 0); controller.stop()
    }
    func test_unknownReplacementAndListenerFailuresCancelResume() {
        for failure in ["nil", "device", "generation", "unhealthy", "unknown", "callback"] {
            let devices = FakePauseDevices(), playback = FakePausePlayback(); let controller = make(devices, playback)
            devices.mic(true)
            switch failure {
            case "nil": devices.mic(nil)
            case "device": devices.mic(false, id: 3)
            case "generation": devices.mic(false, generation: 2)
            case "unhealthy": devices.mic(false, healthy: false)
            case "unknown": devices.route(.unknown)
            default: devices.invalidate?(); devices.mic(false, generation: 0)
            }
            devices.mic(false); XCTAssertEqual(playback.plays, 0, failure); controller.stop()
        }
    }
    func test_duplicateRunningNotificationsRespectExplicitPlay() {
        let devices = FakePauseDevices(), playback = FakePausePlayback(); let controller = make(devices, playback)
        devices.mic(true); playback.play(); devices.mic(true); devices.mic(false)
        XCTAssertEqual(playback.pauses, 1); XCTAssertEqual(playback.plays, 1); controller.stop()
    }
    func test_unknownOutputNeverOwnsInputPause() {
        for late in [false, true] {
            let devices = FakePauseDevices(), playback = FakePausePlayback(); let controller = make(devices, playback)
            if !late { devices.route(.unknown, healthy: false) }
            devices.mic(true)
            if late { devices.route(.unknown, healthy: false) }
            devices.mic(false); XCTAssertEqual(playback.pauses, 1); XCTAssertEqual(playback.plays, 0); controller.stop()
        }
    }
    func test_failedPauseNeverOwnsResumeAndBookkeepingDoesNotCancel() {
        let devices = FakePauseDevices(), playback = FakePausePlayback(); playback.pauseWorks = false
        let controller = make(devices, playback); devices.mic(true); devices.mic(false)
        XCTAssertEqual(playback.plays, 0); controller.stop()
        let other = FakePauseDevices(), player = FakePausePlayback(); let next = make(other, player)
        other.mic(true); other.mic(true); other.mic(false)
        XCTAssertEqual(player.plays, 1); next.stop()
    }
    func test_pauseChangingEpisodeCannotOwnResume() {
        let devices = FakePauseDevices(), playback = FakePausePlayback(); playback.pauseChangesIdentity = true
        let controller = make(devices, playback)
        devices.mic(true); devices.mic(false)
        XCTAssertEqual(playback.pauses, 1); XCTAssertEqual(playback.plays, 0); controller.stop()
    }
    func test_routeMatrixSameIDAndDuplicateSamples() {
        let devices = FakePauseDevices(), playback = FakePausePlayback(); let controller = make(devices, playback)
        devices.route(); devices.route(.builtInSpeakers); devices.route(.builtInSpeakers)
        XCTAssertEqual(playback.pauses, 1); XCTAssertEqual(playback.plays, 0); controller.stop()
    }
    func test_everyOutputSample_refreshesTheRoute_evenAnUnhealthyOne() {
        let devices = FakePauseDevices(), playback = FakePausePlayback()
        var refreshes = 0
        let controller = MacAutomaticPause(observer: devices, snapshot: { playback.value },
                                           pause: { playback.pause() }, play: { playback.play() }, callsEnabled: true,
                                           onOutputSample: { refreshes += 1 })
        controller.start()
        devices.route(); devices.route(.unknown, healthy: false)
        XCTAssertEqual(refreshes, 2); controller.stop()
    }
    func test_testHostNeverInstallsLiveObserver() {
        XCTAssertTrue(MacAutomaticPause.shouldInstall(isTestHost: false))
        XCTAssertFalse(MacAutomaticPause.shouldInstall(isTestHost: true))
        XCTAssertFalse(MacAutomaticPause.isRunning)
    }
}
