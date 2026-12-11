import XCTest
import CoreAudio
@testable import YourPods

@MainActor
private final class FakeAudioProperties: MacAudioPropertyAccess {
    struct Key: Hashable { var object: UInt32; var selector: UInt32; var scope: UInt32 }
    var values: [Key: [UInt32]] = [:]
    var failures: Set<Key> = []
    var listenerFailures: Set<Key> = []
    var kinds: [UInt32: UInt32] = [7: kAudioStreamTerminalTypeHeadphones, 8: kAudioStreamTerminalTypeSpeaker]
    /// Source IDs whose kind query fails, as it does on a MacBook's built-in output ('who?').
    var kindFailures: Set<UInt32> = []
    var callbacks: [Key: [@MainActor @Sendable () -> Void]] = [:]
    var additions = 0, removals = 0
    func key(_ object: UInt32, _ selector: UInt32, _ scope: UInt32 = kAudioObjectPropertyScopeGlobal) -> Key {
        Key(object: object, selector: selector, scope: scope)
    }
    func set(_ object: UInt32, _ selector: UInt32, _ value: [UInt32], _ scope: UInt32 = kAudioObjectPropertyScopeGlobal) {
        values[key(object, selector, scope)] = value
    }
    func read(_ object: UInt32, selector: UInt32, scope: UInt32) throws -> [UInt32]? {
        let key = key(object, selector, scope)
        if failures.contains(key) { throw MacAudioPropertyError.status(-1) }
        return values[key]
    }
    func sourceKind(_ object: UInt32, id: UInt32) throws -> UInt32? {
        if kindFailures.contains(id) { throw MacAudioPropertyError.status(Int32(bitPattern: 0x7768_6F3F)) } // 'who?'
        return kinds[id]
    }
    func listen(_ object: UInt32, selector: UInt32, scope: UInt32,
                handler: @escaping @MainActor @Sendable () -> Void) throws -> (() -> Void)? {
        let key = key(object, selector, scope)
        if listenerFailures.contains(key) { throw MacAudioPropertyError.status(-2) }
        guard values[key] != nil else { return nil }
        callbacks[key, default: []].append(handler); additions += 1
        return { self.removals += 1 }
    }
    func emit(_ object: UInt32, _ selector: UInt32, _ scope: UInt32 = kAudioObjectPropertyScopeGlobal) {
        callbacks[key(object, selector, scope)]?.last?()
    }
    func prepare() {
        set(UInt32(kAudioObjectSystemObject), kAudioHardwarePropertyDefaultOutputDevice, [2])
        set(UInt32(kAudioObjectSystemObject), kAudioHardwarePropertyDefaultInputDevice, [3])
        set(UInt32(kAudioObjectSystemObject), kAudioHardwarePropertyServiceRestarted, [0])
        set(2, kAudioDevicePropertyTransportType, [kAudioDeviceTransportTypeBuiltIn])
        set(2, kAudioDevicePropertyDataSource, [7], kAudioObjectPropertyScopeOutput)
        set(2, kAudioDevicePropertyJackIsConnected, [1], kAudioObjectPropertyScopeOutput)
        set(2, kAudioDevicePropertyStreams, [4], kAudioObjectPropertyScopeOutput)
        set(4, kAudioStreamPropertyTerminalType, [kAudioStreamTerminalTypeHeadphones])
        set(3, kAudioDevicePropertyDeviceIsRunningSomewhere, [1])
    }
    /// Output 2 as recorded on a MacBook Pro (macOS 27, arm64): transport 'bltn', the selected data source is
    /// the IOAudio port sub-type ('ispk' / 'hdpn'), the data-source kind query fails ('who?'), the stream
    /// reports USB-style terminal types (0x0301 / 0x0302) and there is no jack property.
    func prepareMacBook(headphones: Bool) {
        prepare()
        set(2, kAudioDevicePropertyDataSource, [headphones ? RouteCodes.hdpn : RouteCodes.ispk], kAudioObjectPropertyScopeOutput)
        set(4, kAudioStreamPropertyTerminalType, [headphones ? RouteCodes.usbHeadphones : RouteCodes.usbSpeaker])
        values[key(2, kAudioDevicePropertyJackIsConnected, kAudioObjectPropertyScopeOutput)] = nil
        kindFailures = [RouteCodes.ispk, RouteCodes.hdpn]
    }
}
/// FourCC and USB terminal codes as the HAL reports them (IOAudioTypes.h; USB Audio Terminal Types 1.0).
private enum RouteCodes {
    static let ispk: UInt32 = 0x6973_706B, hdpn: UInt32 = 0x6864_706E, espk: UInt32 = 0x6573_706B
    static let usbSpeaker: UInt32 = 0x0301, usbHeadphones: UInt32 = 0x0302, usbHeadset: UInt32 = 0x0402
}
@MainActor
final class MacAudioDeviceObserverTests: XCTestCase {
    func test_structuredOutputClassification() {
        let builtIn = kAudioDeviceTransportTypeBuiltIn, speaker = kAudioStreamTerminalTypeSpeaker,
            headphones = kAudioStreamTerminalTypeHeadphones
        let rows: [(UInt32?, [UInt32]?, [UInt32]?, MacOutputKind)] = [
            (builtIn, [headphones], [headphones], .headphones),
            (builtIn, [speaker], [speaker], .builtInSpeakers),
            (kAudioDeviceTransportTypeBluetooth, nil, nil, .bluetooth),
            (kAudioDeviceTransportTypeBluetoothLE, nil, nil, .bluetooth),
            (builtIn, nil, [speaker], .builtInSpeakers),
            (builtIn, [speaker], nil, .builtInSpeakers),
            (builtIn, [123], [speaker], .builtInSpeakers), // gap8-2: an unrecognized code is no evidence, not a veto
            (builtIn, [headphones], [speaker], .unknown),
            (builtIn, nil, nil, .unknown), (nil, [speaker], [speaker], .unknown),
            (kAudioDeviceTransportTypeUSB, nil, [speaker], .other),
        ]
        for (transport, sources, terminals, expected) in rows {
            XCTAssertEqual(MacAudioDeviceObserver.outputKind(transport: transport, dataSourceKinds: sources,
                                                             terminalTypes: terminals), expected)
        }
    }
    // gap8-1: kAudioDevicePropertyDataSourceKindForID fails on the built-in device, so a failed (or absent)
    // kind read is "no evidence": the sample stays healthy and the stream's terminal type decides.
    func test_failedOrAbsentDataSourceKindFallsBackToTerminalTypeAndStaysHealthy() {
        for problem in ["throws", "absent"] {
            let access = FakeAudioProperties(); access.prepare()
            if problem == "throws" { access.kindFailures = [7] } else { access.kinds[7] = nil }
            let observer = MacAudioDeviceObserver(access: access)
            var outputs: [MacPauseOutputSnapshot] = []
            observer.start(onOutput: { outputs.append($0) }, onInput: { _ in }, onInvalidation: {})
            XCTAssertEqual(outputs.last?.monitoringHealthy, true, problem)
            XCTAssertEqual(outputs.last?.kind, .headphones, problem)
            observer.stop(); XCTAssertEqual(access.additions, access.removals)
        }
    }
    // gap8-2: real built-in and USB streams report numeric USB terminal types and the IOAudio port sub-types,
    // not 'spkr' / 'hdph'. Rows marked "recorded" are read-only HAL dumps from a MacBook Pro on macOS 27.0.1.
    func test_realHardwareEvidenceClassifiesEachRoute() {
        let builtIn = kAudioDeviceTransportTypeBuiltIn, usb = kAudioDeviceTransportTypeUSB,
            blue = kAudioDeviceTransportTypeBluetooth, virtual = kAudioDeviceTransportTypeVirtual,
            speaker = kAudioStreamTerminalTypeSpeaker, headphones = kAudioStreamTerminalTypeHeadphones
        typealias Row = (String, UInt32?, [UInt32]?, [UInt32]?, [UInt32]?, MacOutputKind)
        let rows: [Row] = [
            ("recorded: MacBook Pro Speakers", builtIn, [RouteCodes.ispk], [], [RouteCodes.usbSpeaker], .builtInSpeakers),
            ("recorded: AirPods output", blue, [], [], [headphones], .bluetooth),
            ("recorded: Teams virtual driver", virtual, [0], [], [speaker], .other),
            ("built-in speaker by terminal alone", builtIn, nil, nil, [RouteCodes.usbSpeaker], .builtInSpeakers),
            ("built-in speaker by source alone", builtIn, [RouteCodes.ispk], nil, nil, .builtInSpeakers),
            ("built-in headphones", builtIn, [RouteCodes.hdpn], nil, [RouteCodes.usbHeadphones], .headphones),
            ("built-in headphones by source alone", builtIn, [RouteCodes.hdpn], nil, nil, .headphones),
            ("built-in headphones by terminal alone", builtIn, nil, nil, [RouteCodes.usbHeadphones], .headphones),
            ("headphone source with speaker terminal conflicts", builtIn, [RouteCodes.hdpn], nil, [RouteCodes.usbSpeaker], .unknown),
            ("external speaker source is not the built-in speaker", builtIn, [RouteCodes.espk], nil, nil, .unknown),
            ("terminal type 0 is no evidence", builtIn, nil, nil, [0], .unknown),
            ("unrecognized evidence is ignored beside a recognized piece", builtIn, nil, [123], [speaker], .builtInSpeakers),
            ("Bluetooth reporting terminal type 0", blue, nil, nil, [0], .bluetooth),
            ("Bluetooth reporting a numeric code", blue, nil, nil, [RouteCodes.usbHeadset], .bluetooth),
            ("USB headset", usb, nil, nil, [RouteCodes.usbHeadset], .headphones),
            ("USB headphones", usb, nil, nil, [RouteCodes.usbHeadphones], .headphones),
            ("USB speaker", usb, nil, nil, [RouteCodes.usbSpeaker], .other),
            ("source IDs mean nothing off the built-in device", usb, [RouteCodes.ispk], nil, nil, .unknown),
        ]
        for (name, transport, ids, kinds, terminals, expected) in rows {
            XCTAssertEqual(MacAudioDeviceObserver.outputKind(transport: transport, dataSourceIDs: ids,
                dataSourceKinds: kinds, terminalTypes: terminals), expected, name)
        }
    }
    func test_macBookRouteFixtureReadsHealthyAndClassifiedThroughTheObserver() {
        for (headphones, expected) in [(false, MacOutputKind.builtInSpeakers), (true, .headphones)] {
            let access = FakeAudioProperties(); access.prepareMacBook(headphones: headphones)
            let observer = MacAudioDeviceObserver(access: access)
            var outputs: [MacPauseOutputSnapshot] = []
            observer.start(onOutput: { outputs.append($0) }, onInput: { _ in }, onInvalidation: {})
            XCTAssertEqual(outputs.last?.kind, expected)
            XCTAssertEqual(outputs.last?.monitoringHealthy, true)
            observer.stop(); XCTAssertEqual(access.additions, access.removals)
        }
    }
    func test_Scenario_unpluggingWiredHeadphonesFromAMacBookPausesPlayback() {
        let access = FakeAudioProperties(); access.prepareMacBook(headphones: true)
        access.set(3, kAudioDevicePropertyDeviceIsRunningSomewhere, [0]) // no call in progress
        var intends = true, pauses = 0
        let controller = MacAutomaticPause(observer: MacAudioDeviceObserver(access: access),
            snapshot: { MacPausePlaybackSnapshot(podcastUrl: "feed", guid: "guid", intendsPlayback: intends, commandRevision: 0) },
            pause: { pauses += 1; intends = false }, play: {}, callsEnabled: true)
        controller.start()
        XCTAssertEqual(pauses, 0)
        access.set(2, kAudioDevicePropertyDataSource, [RouteCodes.ispk], kAudioObjectPropertyScopeOutput)
        access.set(4, kAudioStreamPropertyTerminalType, [RouteCodes.usbSpeaker])
        access.emit(2, kAudioDevicePropertyDataSource, kAudioObjectPropertyScopeOutput)
        XCTAssertEqual(pauses, 1)
        controller.stop()
    }
    // gap8-4: after coreaudiod restarts, object IDs and listeners are dead; the observer must rebuild both.
    func test_serviceRestartRemovesOldListenersRebuildsThemAndReReads() {
        let access = FakeAudioProperties(); access.prepare()
        let system = UInt32(kAudioObjectSystemObject)
        let observer = MacAudioDeviceObserver(access: access)
        var outputs: [MacPauseOutputSnapshot] = [], inputs: [MacPauseInputSnapshot] = []; var invalidations = 0
        observer.start(onOutput: { outputs.append($0) }, onInput: { inputs.append($0) }, onInvalidation: { invalidations += 1 })
        let staleCallbacks = [access.key(system, kAudioHardwarePropertyDefaultOutputDevice),
                              access.key(2, kAudioDevicePropertyDataSource, kAudioObjectPropertyScopeOutput),
                              access.key(3, kAudioDevicePropertyDeviceIsRunningSomewhere)].compactMap { access.callbacks[$0]?.last }
        XCTAssertEqual(staleCallbacks.count, 3)
        let registered = access.additions, outputCount = outputs.count, inputCount = inputs.count
        access.set(2, kAudioDevicePropertyDataSource, [8], kAudioObjectPropertyScopeOutput)
        access.set(4, kAudioStreamPropertyTerminalType, [kAudioStreamTerminalTypeSpeaker])
        access.emit(system, kAudioHardwarePropertyServiceRestarted)
        XCTAssertEqual(invalidations, 1)
        XCTAssertEqual(access.removals, registered, "every pre-restart listener is removed")
        XCTAssertEqual(access.additions, registered * 2, "every listener is added again")
        XCTAssertGreaterThan(outputs.count, outputCount); XCTAssertGreaterThan(inputs.count, inputCount)
        XCTAssertEqual(outputs.last?.kind, .builtInSpeakers)
        XCTAssertEqual(outputs.last?.monitoringHealthy, true); XCTAssertEqual(inputs.last?.monitoringHealthy, true)
        let seen = outputs.count + inputs.count
        for stale in staleCallbacks { stale() }
        XCTAssertEqual(outputs.count + inputs.count, seen, "callbacks of the dead listeners are ignored")
        access.set(2, kAudioDevicePropertyDataSource, [7], kAudioObjectPropertyScopeOutput)
        access.set(4, kAudioStreamPropertyTerminalType, [kAudioStreamTerminalTypeHeadphones])
        access.emit(2, kAudioDevicePropertyDataSource, kAudioObjectPropertyScopeOutput)
        XCTAssertEqual(outputs.last?.kind, .headphones, "the rebuilt listeners work")
        observer.stop(); XCTAssertEqual(access.additions, access.removals)
    }
    func test_serviceRestartedListenerIsAddedWithoutAHasPropertyAnswer() {
        // Recorded on macOS 27.0.1: AudioObjectHasProperty(system, 'srst') is false, yet adding the listener succeeds.
        XCTAssertFalse(MacAudioListenerPolicy.requiresExistingProperty(selector: kAudioHardwarePropertyServiceRestarted))
        for selector in [kAudioHardwarePropertyDefaultOutputDevice, kAudioDevicePropertyDataSource,
                         kAudioDevicePropertyDeviceIsRunningSomewhere, kAudioStreamPropertyTerminalType] {
            XCTAssertTrue(MacAudioListenerPolicy.requiresExistingProperty(selector: selector), "\(selector)")
        }
    }
    // macshell-2: kAudioDevicePropertyDeviceIsRunningSomewhere is device-wide, so on a duplex default device
    // (a USB headset) the app's own output is indistinguishable from a call. Such a sample is unhealthy.
    func test_inputSignalAppliesOnlyWhenTheInputIsNotAlsoTheOutput() {
        XCTAssertFalse(MacAudioDeviceObserver.inputSignalApplies(inputDevice: 2, outputDevice: 2))
        XCTAssertTrue(MacAudioDeviceObserver.inputSignalApplies(inputDevice: 3, outputDevice: 2))
        XCTAssertTrue(MacAudioDeviceObserver.inputSignalApplies(inputDevice: 3, outputDevice: nil))
    }
    func test_duplexDefaultDeviceNeverReportsItsOwnOutputAsMicrophoneUse() {
        let access = FakeAudioProperties(); access.prepare()
        let system = UInt32(kAudioObjectSystemObject)
        access.set(system, kAudioHardwarePropertyDefaultInputDevice, [2]) // one headset is both defaults
        access.set(2, kAudioDevicePropertyDeviceIsRunningSomewhere, [1]) // running because we are playing
        let observer = MacAudioDeviceObserver(access: access)
        var inputs: [MacPauseInputSnapshot] = []
        observer.start(onOutput: { _ in }, onInput: { inputs.append($0) }, onInvalidation: {})
        XCTAssertEqual(inputs.last?.monitoringHealthy, false); XCTAssertNil(inputs.last?.running)
        access.set(2, kAudioDevicePropertyDeviceIsRunningSomewhere, [0])
        access.emit(2, kAudioDevicePropertyDeviceIsRunningSomewhere)
        XCTAssertEqual(inputs.last?.monitoringHealthy, false); XCTAssertNil(inputs.last?.running)
        // Playback moves to the speakers: the headset is only a microphone again, and its flag counts.
        access.set(system, kAudioHardwarePropertyDefaultOutputDevice, [9])
        access.emit(system, kAudioHardwarePropertyDefaultOutputDevice)
        access.set(2, kAudioDevicePropertyDeviceIsRunningSomewhere, [1])
        access.emit(2, kAudioDevicePropertyDeviceIsRunningSomewhere)
        XCTAssertEqual(inputs.last?.monitoringHealthy, true); XCTAssertEqual(inputs.last?.running, true)
        observer.stop(); XCTAssertEqual(access.additions, access.removals)
    }
    func test_Scenario_playingThroughADuplexHeadsetNeitherPausesNorLoops() {
        let access = FakeAudioProperties(); access.prepare()
        let system = UInt32(kAudioObjectSystemObject)
        access.set(system, kAudioHardwarePropertyDefaultInputDevice, [2])
        access.set(2, kAudioDevicePropertyDeviceIsRunningSomewhere, [0])
        var intends = false, pauses = 0, plays = 0
        let controller = MacAutomaticPause(observer: MacAudioDeviceObserver(access: access),
            snapshot: { MacPausePlaybackSnapshot(podcastUrl: "feed", guid: "guid", intendsPlayback: intends, commandRevision: 0) },
            pause: { pauses += 1; intends = false }, play: { plays += 1; intends = true }, callsEnabled: true)
        controller.start()
        for running in [UInt32(1), 0, 1, 0] { // IO starts and stops with each Play and Pause
            if running == 1 { intends = true }
            access.set(2, kAudioDevicePropertyDeviceIsRunningSomewhere, [running])
            access.emit(2, kAudioDevicePropertyDeviceIsRunningSomewhere)
        }
        XCTAssertEqual(pauses, 0); XCTAssertEqual(plays, 0)
        controller.stop()
    }
    func test_sameOutputIDJackAndDataSourceChangesAreReRead() {
        for selector in [kAudioDevicePropertyDataSource, kAudioDevicePropertyJackIsConnected, kAudioDevicePropertyStreams,
                         kAudioStreamPropertyTerminalType] {
            let access = FakeAudioProperties(); access.prepare()
            let observer = MacAudioDeviceObserver(access: access)
            var outputs: [MacPauseOutputSnapshot] = []
            observer.start(onOutput: { outputs.append($0) }, onInput: { _ in }, onInvalidation: {})
            XCTAssertEqual(outputs.last?.kind, .headphones)
            access.set(2, kAudioDevicePropertyDataSource, [8], kAudioObjectPropertyScopeOutput)
            access.set(4, kAudioStreamPropertyTerminalType, [kAudioStreamTerminalTypeSpeaker])
            access.emit(selector == kAudioStreamPropertyTerminalType ? 4 : 2, selector,
                        selector == kAudioStreamPropertyTerminalType ? kAudioObjectPropertyScopeGlobal : kAudioObjectPropertyScopeOutput)
            XCTAssertEqual(outputs.last?.kind, .builtInSpeakers)
            XCTAssertEqual(outputs.last?.deviceID, 2)
            observer.stop(); XCTAssertEqual(access.additions, access.removals)
        }
    }
    func test_replacementRemovesOldListenersAndIgnoresOldCallbacks() {
        let access = FakeAudioProperties(); access.prepare()
        let observer = MacAudioDeviceObserver(access: access)
        var inputs: [MacPauseInputSnapshot] = []; var invalidations = 0
        observer.start(onOutput: { _ in }, onInput: { inputs.append($0) }, onInvalidation: { invalidations += 1 })
        XCTAssertEqual(inputs.last?.running, true)
        let old = access.callbacks[access.key(3, kAudioDevicePropertyDeviceIsRunningSomewhere)]?.last
        access.set(UInt32(kAudioObjectSystemObject), kAudioHardwarePropertyDefaultInputDevice, [5])
        access.set(5, kAudioDevicePropertyDeviceIsRunningSomewhere, [0])
        access.emit(UInt32(kAudioObjectSystemObject), kAudioHardwarePropertyDefaultInputDevice)
        XCTAssertEqual(invalidations, 1); XCTAssertEqual(inputs.last?.deviceID, 5)
        XCTAssertEqual(inputs.last?.running, false); XCTAssertEqual(inputs.last?.generation, 2)
        let count = inputs.count; old?(); XCTAssertEqual(inputs.count, count)
        XCTAssertGreaterThan(access.removals, 0)
        observer.stop(); observer.stop(); XCTAssertEqual(access.additions, access.removals)
        old?(); XCTAssertEqual(inputs.count, count)
    }
    func test_outputReplacementInvalidatesBeforeNewReadAndRejectsQueuedCallbacks() {
        let access = FakeAudioProperties(); access.prepare()
        let observer = MacAudioDeviceObserver(access: access)
        var events: [String] = []
        observer.start(onOutput: { events.append($0.kind == .unknown ? "unknown" : "output") },
                       onInput: { _ in }, onInvalidation: { events.append("invalidate") })
        let old = access.callbacks[access.key(2, kAudioDevicePropertyDataSource, kAudioObjectPropertyScopeOutput)]?.last
        access.set(UInt32(kAudioObjectSystemObject), kAudioHardwarePropertyDefaultOutputDevice, [9])
        access.emit(UInt32(kAudioObjectSystemObject), kAudioHardwarePropertyDefaultOutputDevice)
        XCTAssertEqual(Array(events.suffix(2)), ["invalidate", "unknown"])
        let count = events.count; old?(); XCTAssertEqual(events.count, count)
        observer.stop(); XCTAssertEqual(access.additions, access.removals)
    }
    func test_optionalTerminalPropertyAbsenceUsesConfirmedSourceKind() {
        let access = FakeAudioProperties(); access.prepare()
        access.values[access.key(4, kAudioStreamPropertyTerminalType)] = nil
        let observer = MacAudioDeviceObserver(access: access)
        var outputs: [MacPauseOutputSnapshot] = []
        observer.start(onOutput: { outputs.append($0) }, onInput: { _ in }, onInvalidation: {})
        XCTAssertEqual(outputs.last?.kind, .headphones)
        XCTAssertEqual(outputs.last?.monitoringHealthy, true)
        observer.stop(); XCTAssertEqual(access.additions, access.removals)
    }
    func test_transientDefaultFailureRecoversAfterAuthoritativeSameDeviceRevalidation() {
        for isInput in [false, true] {
            let access = FakeAudioProperties(); access.prepare()
            let observer = MacAudioDeviceObserver(access: access)
            var outputs: [MacPauseOutputSnapshot] = [], inputs: [MacPauseInputSnapshot] = []
            observer.start(onOutput: { outputs.append($0) }, onInput: { inputs.append($0) }, onInvalidation: {})
            let selector = isInput ? kAudioHardwarePropertyDefaultInputDevice : kAudioHardwarePropertyDefaultOutputDevice
            access.failures = [access.key(UInt32(kAudioObjectSystemObject), selector)]
            access.emit(UInt32(kAudioObjectSystemObject), selector)
            if isInput {
                XCTAssertEqual(inputs.last?.monitoringHealthy, false); XCTAssertNil(inputs.last?.running)
                access.emit(3, kAudioDevicePropertyDeviceIsRunningSomewhere)
                XCTAssertEqual(inputs.last?.monitoringHealthy, false)
            } else {
                XCTAssertEqual(outputs.last?.monitoringHealthy, false); XCTAssertEqual(outputs.last?.kind, .unknown)
                access.set(2, kAudioDevicePropertyDataSource, [8], kAudioObjectPropertyScopeOutput)
                access.set(4, kAudioStreamPropertyTerminalType, [kAudioStreamTerminalTypeSpeaker])
                access.emit(2, kAudioDevicePropertyDataSource, kAudioObjectPropertyScopeOutput)
                XCTAssertEqual(outputs.last?.monitoringHealthy, false); XCTAssertEqual(outputs.last?.kind, .unknown)
            }
            access.failures = []
            if isInput {
                access.emit(3, kAudioDevicePropertyDeviceIsRunningSomewhere)
                XCTAssertEqual(inputs.last?.monitoringHealthy, true); XCTAssertEqual(inputs.last?.running, true)
            } else {
                access.emit(2, kAudioDevicePropertyDataSource, kAudioObjectPropertyScopeOutput)
                XCTAssertEqual(outputs.last?.monitoringHealthy, true); XCTAssertEqual(outputs.last?.kind, .builtInSpeakers)
            }
            observer.stop(); XCTAssertEqual(access.additions, access.removals)
        }
    }
    func test_requiredRegistrationFailureStaysUnhealthyAfterSuccessfulDefaultRevalidation() {
        for isInput in [false, true] {
            let access = FakeAudioProperties(); access.prepare()
            let device = UInt32(isInput ? 3 : 2)
            let property = isInput ? kAudioDevicePropertyDeviceIsRunningSomewhere : kAudioDevicePropertyDataSource
            let scope = isInput ? kAudioObjectPropertyScopeGlobal : kAudioObjectPropertyScopeOutput
            access.listenerFailures = [access.key(device, property, scope)]
            let observer = MacAudioDeviceObserver(access: access)
            var outputs: [MacPauseOutputSnapshot] = [], inputs: [MacPauseInputSnapshot] = []
            observer.start(onOutput: { outputs.append($0) }, onInput: { inputs.append($0) }, onInvalidation: {})
            let selector = isInput ? kAudioHardwarePropertyDefaultInputDevice : kAudioHardwarePropertyDefaultOutputDevice
            access.failures = [access.key(UInt32(kAudioObjectSystemObject), selector)]
            access.emit(UInt32(kAudioObjectSystemObject), selector); access.failures = []
            access.emit(UInt32(kAudioObjectSystemObject), selector)
            if isInput { XCTAssertEqual(inputs.last?.monitoringHealthy, false); XCTAssertNil(inputs.last?.running) }
            else { XCTAssertEqual(outputs.last?.monitoringHealthy, false); XCTAssertEqual(outputs.last?.kind, .unknown) }
            observer.stop(); XCTAssertEqual(access.additions, access.removals)
        }
    }
    func test_registrationFailureAndMalformedSizesInvalidate() {
        for problem in ["registration", "array", "input", "system", "read"] {
            let access = FakeAudioProperties(); access.prepare()
            switch problem {
            case "registration": access.listenerFailures = [access.key(2, kAudioDevicePropertyDataSource, kAudioObjectPropertyScopeOutput)]
            case "array": access.set(2, kAudioDevicePropertyTransportType, [])
            case "input": access.set(3, kAudioDevicePropertyDeviceIsRunningSomewhere, [0, 1])
            case "system": access.listenerFailures = [access.key(UInt32(kAudioObjectSystemObject), kAudioHardwarePropertyDefaultOutputDevice)]
            default: access.failures = [access.key(2, kAudioDevicePropertyStreams, kAudioObjectPropertyScopeOutput)]
            }
            let observer = MacAudioDeviceObserver(access: access)
            var outputs: [MacPauseOutputSnapshot] = [], inputs: [MacPauseInputSnapshot] = []
            observer.start(onOutput: { outputs.append($0) }, onInput: { inputs.append($0) }, onInvalidation: {})
            if problem == "input" { XCTAssertNil(inputs.last?.running); XCTAssertEqual(inputs.last?.monitoringHealthy, false) }
            else { XCTAssertEqual(outputs.last?.kind, .unknown); XCTAssertEqual(outputs.last?.monitoringHealthy, false) }
            observer.stop(); XCTAssertEqual(access.additions, access.removals)
        }
    }
}
