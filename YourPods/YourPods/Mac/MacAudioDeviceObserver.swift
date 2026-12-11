import CoreAudio
import Foundation
import os

/// Property access and balanced listener removals, injectable without opening audio devices.
@MainActor
protocol MacAudioPropertyAccess: AnyObject {
    func read(_ object: UInt32, selector: UInt32, scope: UInt32) throws -> [UInt32]?
    func sourceKind(_ object: UInt32, id: UInt32) throws -> UInt32?
    func listen(_ object: UInt32, selector: UInt32, scope: UInt32,
                handler: @escaping @MainActor @Sendable () -> Void) throws -> (() -> Void)?
}
enum MacAudioPropertyError: Error { case status(Int32), malformed }
/// Which listeners may be added without AudioObjectHasProperty first answering yes.
enum MacAudioListenerPolicy {
    /// AudioObjectHasProperty answers no for kAudioHardwarePropertyServiceRestarted on the system object
    /// (recorded on macOS 27.0.1), although adding a listener for it succeeds. Gating that listener on
    /// HasProperty would silently never install it.
    static func requiresExistingProperty(selector: UInt32) -> Bool { selector != kAudioHardwarePropertyServiceRestarted }
}
/// Read-only HAL access. It never creates an audio unit or requests microphone capture.
@MainActor
private final class CoreAudioPropertyAccess: MacAudioPropertyAccess {
    private static func address(_ selector: UInt32, _ scope: UInt32) -> AudioObjectPropertyAddress {
        .init(mSelector: selector, mScope: scope, mElement: kAudioObjectPropertyElementMain)
    }
    func read(_ object: UInt32, selector: UInt32, scope: UInt32) throws -> [UInt32]? {
        var address = Self.address(selector, scope)
        guard AudioObjectHasProperty(object, &address) else { return nil }
        var size: UInt32 = 0
        let status = AudioObjectGetPropertyDataSize(object, &address, 0, nil, &size)
        guard status == noErr else { throw MacAudioPropertyError.status(status) }
        guard size % UInt32(MemoryLayout<UInt32>.size) == 0, size <= 65_536 else {
            throw MacAudioPropertyError.malformed
        }
        guard size > 0 else { return [] }
        let expectedSize = size
        var values = [UInt32](repeating: 0, count: Int(size) / MemoryLayout<UInt32>.size)
        let readStatus = values.withUnsafeMutableBytes { buffer in
            guard let base = buffer.baseAddress else { return OSStatus(kAudioHardwareBadPropertySizeError) }
            return AudioObjectGetPropertyData(object, &address, 0, nil, &size, base)
        }
        guard readStatus == noErr else { throw MacAudioPropertyError.status(readStatus) }
        guard size == expectedSize else { throw MacAudioPropertyError.malformed }
        return values
    }
    func sourceKind(_ object: UInt32, id: UInt32) throws -> UInt32? {
        var address = Self.address(kAudioDevicePropertyDataSourceKindForID, kAudioObjectPropertyScopeOutput)
        guard AudioObjectHasProperty(object, &address) else { return nil }
        var input = id, output: UInt32 = 0
        let status = withUnsafeMutablePointer(to: &input) { inputPointer in
            withUnsafeMutablePointer(to: &output) { outputPointer in
                var translation = AudioValueTranslation(mInputData: inputPointer,
                    mInputDataSize: UInt32(MemoryLayout<UInt32>.size), mOutputData: outputPointer,
                    mOutputDataSize: UInt32(MemoryLayout<UInt32>.size))
                var size = UInt32(MemoryLayout<AudioValueTranslation>.size)
                let result = AudioObjectGetPropertyData(object, &address, 0, nil, &size, &translation)
                guard size == UInt32(MemoryLayout<AudioValueTranslation>.size),
                      translation.mOutputDataSize == UInt32(MemoryLayout<UInt32>.size) else { return OSStatus(-1) }
                return result
            }
        }
        guard status == noErr else { throw MacAudioPropertyError.status(status) }
        return output
    }
    func listen(_ object: UInt32, selector: UInt32, scope: UInt32,
                handler: @escaping @MainActor @Sendable () -> Void) throws -> (() -> Void)? {
        var address = Self.address(selector, scope)
        guard !MacAudioListenerPolicy.requiresExistingProperty(selector: selector)
                || AudioObjectHasProperty(object, &address) else { return nil }
        let block: AudioObjectPropertyListenerBlock = { @Sendable _, _ in
            performOnMainActor { handler() }
        }
        let status = AudioObjectAddPropertyListenerBlock(object, &address, DispatchQueue.main, block)
        guard status == noErr else { throw MacAudioPropertyError.status(status) }
        return {
            var address = Self.address(selector, scope)
            let status = AudioObjectRemovePropertyListenerBlock(object, &address, DispatchQueue.main, block)
            if status != noErr {
                Logger(subsystem: "com.yourpods", category: "MacAutomaticPause")
                    .error("⟦mac-auto-pause⟧ listenerRemove status=\(status)")
            }
        }
    }
}

@MainActor
final class MacAudioDeviceObserver: MacAudioDeviceObserving {
    private static let logger = Logger(subsystem: "com.yourpods", category: "MacAutomaticPause")
    private let access: any MacAudioPropertyAccess
    private var outputHandler: (@MainActor (MacPauseOutputSnapshot) -> Void)?
    private var inputHandler: (@MainActor (MacPauseInputSnapshot) -> Void)?
    private var invalidation: (@MainActor () -> Void)?
    private var systemRemovals: [() -> Void] = [], outputRemovals: [() -> Void] = [], inputRemovals: [() -> Void] = []
    private var active = false
    private var lifecycle: UInt64 = 0, outputGeneration: UInt64 = 0, inputGeneration: UInt64 = 0
    private var outputDevice: UInt32?, inputDevice: UInt32?
    private var systemOutputHealthy = false, systemInputHealthy = false
    // Listener health survives transient reads; each callback revalidates the authoritative default.
    private var outputHealthy = false, inputHealthy = false

    init(access: any MacAudioPropertyAccess) { self.access = access }
    convenience init() { self.init(access: CoreAudioPropertyAccess()) }

    /// What one reading says about the route. Anything else is no evidence either way.
    private enum RouteEvidence { case speaker, headphones }
    /// Terminal types as the HAL reports them: CoreAudio's four-character constants (virtual drivers), and the
    /// USB Audio Class numbers that built-in and USB streams report (0x0301 speaker, 0x0302 headphones,
    /// 0x0402 headset; USB Audio Terminal Types 1.0).
    private static func evidence(terminal code: UInt32) -> RouteEvidence? {
        switch code {
        case kAudioStreamTerminalTypeSpeaker, 0x0301: .speaker
        case kAudioStreamTerminalTypeHeadphones, 0x0302, 0x0402: .headphones
        default: nil
        }
    }
    /// The selected data-source ID of a built-in output is an IOAudio port sub-type (IOAudioTypes.h), so only
    /// 'ispk' and 'hdpn' are read as a route. Other devices' source IDs are opaque; 'espk' (an external speaker
    /// on the jack) says nothing about the built-in speakers.
    private static func evidence(builtInDataSource id: UInt32) -> RouteEvidence? {
        switch id {
        case 0x6973_706B: .speaker // 'ispk'
        case 0x6864_706E: .headphones // 'hdpn'
        default: nil
        }
    }

    /// Classifies an output from transport type and whatever route evidence could be read. Each piece of
    /// evidence is judged on its own: unrecognized or missing evidence is ignored, and recognized evidence that
    /// disagrees (speakers and headphones) is `.unknown`. A Bluetooth transport needs no further evidence.
    static func outputKind(transport: UInt32?, dataSourceIDs: [UInt32]? = nil, dataSourceKinds: [UInt32]?,
                           terminalTypes: [UInt32]?) -> MacOutputKind {
        guard let transport else { return .unknown }
        if transport == kAudioDeviceTransportTypeBluetooth || transport == kAudioDeviceTransportTypeBluetoothLE {
            return .bluetooth
        }
        let builtIn = transport == kAudioDeviceTransportTypeBuiltIn
        var judgments = ((dataSourceKinds ?? []) + (terminalTypes ?? [])).compactMap(evidence(terminal:))
        if builtIn { judgments += (dataSourceIDs ?? []).compactMap(evidence(builtInDataSource:)) }
        let headphones = judgments.contains(.headphones), speakers = judgments.contains(.speaker)
        guard !(headphones && speakers) else { return .unknown }
        if headphones { return .headphones }
        if speakers { return builtIn ? .builtInSpeakers : .other }
        return .unknown
    }

    /// Whether the input device's device-wide "running somewhere" flag can mean another app is using the
    /// microphone. It can't when the input is also the default output: this app's own playback turns it on.
    static func inputSignalApplies(inputDevice: UInt32, outputDevice: UInt32?) -> Bool { inputDevice != outputDevice }

    func start(onOutput: @escaping @MainActor (MacPauseOutputSnapshot) -> Void,
               onInput: @escaping @MainActor (MacPauseInputSnapshot) -> Void,
               onInvalidation: @escaping @MainActor () -> Void) {
        guard !active else { return }
        active = true; lifecycle &+= 1
        outputHandler = onOutput; inputHandler = onInput; invalidation = onInvalidation
        installSystemListeners()
        updateOutput(); updateInput()
    }
    /// Registers the system-object listeners; also called again after coreaudiod restarts.
    private func installSystemListeners() {
        let generation = lifecycle, system = UInt32(kAudioObjectSystemObject)
        systemOutputHealthy = register(system, kAudioHardwarePropertyDefaultOutputDevice, required: true,
            removals: &systemRemovals) { [weak self] in
                guard let self, self.active, self.lifecycle == generation else { return }
                self.updateOutput()
            }
        systemInputHealthy = register(system, kAudioHardwarePropertyDefaultInputDevice, required: true,
            removals: &systemRemovals) { [weak self] in
                guard let self, self.active, self.lifecycle == generation else { return }
                self.updateInput()
            }
        // After the HAL service restarts, every AudioObjectID and added listener must be re-established.
        register(system, kAudioHardwarePropertyServiceRestarted, removals: &systemRemovals) { [weak self] in
            guard let self, self.active, self.lifecycle == generation else { return }
            self.serviceRestarted()
        }
    }
    /// Drops every listener and cached device, then registers and reads everything again, as if the
    /// observer had just started. The policy is invalidated once: nothing seen before the restart still holds.
    private func serviceRestarted() {
        Self.logger.info("⟦mac-auto-pause⟧ serviceRestarted")
        invalidation?()
        lifecycle &+= 1; outputGeneration &+= 1; inputGeneration &+= 1
        remove(&systemRemovals); remove(&outputRemovals); remove(&inputRemovals)
        outputDevice = nil; inputDevice = nil
        installSystemListeners()
        updateOutput(invalidates: false); updateInput(invalidates: false)
    }
    func stop() {
        guard active else { return }
        invalidation?(); active = false; lifecycle &+= 1; outputGeneration &+= 1; inputGeneration &+= 1
        remove(&systemRemovals); remove(&outputRemovals); remove(&inputRemovals)
        outputDevice = nil; inputDevice = nil
        outputHandler = nil; inputHandler = nil; invalidation = nil
    }

    private func scalar(_ object: UInt32, _ selector: UInt32,
                        scope: UInt32 = kAudioObjectPropertyScopeGlobal) throws -> UInt32? {
        guard let values = try access.read(object, selector: selector, scope: scope) else { return nil }
        guard values.count == 1 else { throw MacAudioPropertyError.malformed }
        return values.first
    }
    @discardableResult
    private func register(_ object: UInt32, _ selector: UInt32,
                          scope: UInt32 = kAudioObjectPropertyScopeGlobal, required: Bool = false,
                          removals: inout [() -> Void], handler: @escaping @MainActor @Sendable () -> Void) -> Bool {
        do {
            if let removal = try access.listen(object, selector: selector, scope: scope, handler: handler) {
                removals.append(removal); return true
            }
            if !required { return true }
        } catch { logFailure(error, reason: "listener") }
        Self.logger.error("⟦mac-auto-pause⟧ listenerUnavailable selector=\(selector)")
        return false
    }
    private func remove(_ removals: inout [() -> Void]) {
        let old = removals; removals.removeAll()
        for removal in old { removal() }
    }
    private func updateOutput(rebuild: Bool = false, invalidates: Bool = true) {
        do {
            let raw = try scalar(UInt32(kAudioObjectSystemObject), kAudioHardwarePropertyDefaultOutputDevice)
            let device = raw == UInt32(kAudioObjectUnknown) ? nil : raw
            if device != outputDevice || rebuild || outputGeneration == 0 {
                if outputGeneration > 0, invalidates { invalidation?() }
                // Retain the controller's confirmed baseline until this read completes.
                outputGeneration &+= 1; remove(&outputRemovals); outputDevice = device
                outputHealthy = systemOutputHealthy
                if let device { attachOutput(device) }
            }
            readOutput()
        } catch {
            logFailure(error, reason: "outputRead")
            outputHandler?(.init(deviceID: outputDevice, dataSourceIDs: nil, kind: .unknown, monitoringHealthy: false))
        }
    }
    private func attachOutput(_ device: UInt32) {
        let generation = outputGeneration
        for selector in [kAudioDevicePropertyDataSource, kAudioDevicePropertyJackIsConnected,
                         kAudioDevicePropertyTransportType, kAudioDevicePropertyStreams] {
            let scope = selector == kAudioDevicePropertyTransportType ? kAudioObjectPropertyScopeGlobal : kAudioObjectPropertyScopeOutput
            let success = register(device, selector, scope: scope, required: selector == kAudioDevicePropertyTransportType,
                removals: &outputRemovals) { [weak self] in
                    guard let self, self.active, self.outputDevice == device,
                          self.outputGeneration == generation else { return }
                    if selector == kAudioDevicePropertyStreams { self.updateOutput(rebuild: true) }
                    else { self.updateOutput() }
                }
            outputHealthy = outputHealthy && success
        }
        do {
            let streams = try access.read(device, selector: kAudioDevicePropertyStreams, scope: kAudioObjectPropertyScopeOutput)
            for stream in streams ?? [] {
                let success = register(stream, kAudioStreamPropertyTerminalType,
                    removals: &outputRemovals) { [weak self] in
                        guard let self, self.active, self.outputDevice == device,
                              self.outputGeneration == generation else { return }
                        self.updateOutput()
                    }
                outputHealthy = outputHealthy && success
            }
        } catch { outputHealthy = false; logFailure(error, reason: "streamRead") }
    }
    private func readOutput() {
        guard let device = outputDevice, outputHealthy else {
            outputHandler?(.init(deviceID: outputDevice, dataSourceIDs: nil, kind: .unknown, monitoringHealthy: false)); return
        }
        do {
            guard let transport = try scalar(device, kAudioDevicePropertyTransportType) else { throw MacAudioPropertyError.malformed }
            let sources = try access.read(device, selector: kAudioDevicePropertyDataSource, scope: kAudioObjectPropertyScopeOutput)
            // The kind of a data source is optional evidence: the built-in output reports the property as
            // present but fails the read ('who?'), so a failed or absent kind is simply "no evidence".
            var kinds: [UInt32] = []
            for source in sources ?? [] {
                if let kind = sourceKindIfAvailable(device, id: source) { kinds.append(kind) }
            }
            // Read jack state for health; its numeric value is never interpreted as a route kind.
            if let jack = try scalar(device, kAudioDevicePropertyJackIsConnected, scope: kAudioObjectPropertyScopeOutput), jack > 1 {
                throw MacAudioPropertyError.malformed
            }
            let streams = try access.read(device, selector: kAudioDevicePropertyStreams, scope: kAudioObjectPropertyScopeOutput)
            var terminals: [UInt32]? = streams == nil ? nil : []
            for stream in streams ?? [] {
                if let terminal = try scalar(stream, kAudioStreamPropertyTerminalType) {
                    terminals?.append(terminal)
                }
            }
            let kind = Self.outputKind(transport: transport, dataSourceIDs: sources, dataSourceKinds: kinds,
                                       terminalTypes: terminals)
            if kind == .unknown { logUnclassified(transport: transport, sources: sources, kinds: kinds, terminals: terminals) }
            outputHandler?(.init(deviceID: device, dataSourceIDs: sources?.sorted(), kind: kind, monitoringHealthy: true))
        } catch {
            logFailure(error, reason: "outputRead")
            outputHandler?(.init(deviceID: device, dataSourceIDs: nil, kind: .unknown, monitoringHealthy: false))
        }
    }
    /// A data source's kind, or nil when the device doesn't offer it or the read fails. Never unhealthy.
    private func sourceKindIfAvailable(_ device: UInt32, id: UInt32) -> UInt32? {
        do { return try access.sourceKind(device, id: id) } catch {
            let status: Int32
            if case MacAudioPropertyError.status(let code) = error { status = code } else { status = -1 }
            Self.logger.debug("⟦mac-auto-pause⟧ sourceKindUnavailable status=\(status)")
            return nil
        }
    }
    private func updateInput(invalidates: Bool = true) {
        do {
            let raw = try scalar(UInt32(kAudioObjectSystemObject), kAudioHardwarePropertyDefaultInputDevice)
            let device = raw == UInt32(kAudioObjectUnknown) ? nil : raw
            if device != inputDevice || inputGeneration == 0 {
                if inputGeneration > 0, invalidates { invalidation?() }
                inputGeneration &+= 1; remove(&inputRemovals); inputDevice = device
                inputHealthy = systemInputHealthy
                if let device {
                    let generation = inputGeneration
                    let success = register(device, kAudioDevicePropertyDeviceIsRunningSomewhere, required: true,
                        removals: &inputRemovals) { [weak self] in
                            guard let self, self.active, self.inputDevice == device,
                                  self.inputGeneration == generation else { return }
                            self.updateInput()
                        }
                    inputHealthy = inputHealthy && success
                }
            }
            readInput()
        } catch {
            logFailure(error, reason: "inputRead")
            inputHandler?(.init(deviceID: inputDevice, generation: inputGeneration, running: nil, monitoringHealthy: false))
        }
    }
    private func readInput() {
        guard let device = inputDevice, inputHealthy else {
            inputHandler?(.init(deviceID: inputDevice, generation: inputGeneration, running: nil, monitoringHealthy: false)); return
        }
        do {
            // Read the default output now rather than trust the cached one: the flag below is device-wide.
            let rawOutput = try scalar(UInt32(kAudioObjectSystemObject), kAudioHardwarePropertyDefaultOutputDevice)
            let output = rawOutput == UInt32(kAudioObjectUnknown) ? nil : rawOutput
            guard Self.inputSignalApplies(inputDevice: device, outputDevice: output) else {
                // Our own playback runs this device, so its flag can't say whether another app has the microphone.
                // Reporting it unhealthy never pauses or resumes; per-process input state would be needed to do more.
                Self.logger.debug("⟦mac-auto-pause⟧ inputUnattributable reason=duplexDefaultDevice")
                inputHandler?(.init(deviceID: device, generation: inputGeneration, running: nil, monitoringHealthy: false))
                return
            }
            guard let value = try scalar(device, kAudioDevicePropertyDeviceIsRunningSomewhere), value <= 1 else {
                throw MacAudioPropertyError.malformed
            }
            inputHandler?(.init(deviceID: device, generation: inputGeneration, running: value == 1, monitoringHealthy: true))
        } catch {
            logFailure(error, reason: "inputRead")
            inputHandler?(.init(deviceID: device, generation: inputGeneration, running: nil, monitoringHealthy: false))
        }
    }
    /// So a signed-build run shows why nothing paused. FourCC codes only, never device names.
    private func logUnclassified(transport: UInt32, sources: [UInt32]?, kinds: [UInt32], terminals: [UInt32]?) {
        func codes(_ values: [UInt32]?) -> String { (values ?? []).map(MacAudioDeviceProbe.fourCC).joined(separator: ",") }
        let transport = MacAudioDeviceProbe.fourCC(transport), sources = codes(sources), kinds = codes(kinds),
            terminals = codes(terminals)
        Self.logger.info("⟦mac-auto-pause⟧ unclassifiedRoute transport=\(transport, privacy: .public) sources=\(sources, privacy: .public) kinds=\(kinds, privacy: .public) terminals=\(terminals, privacy: .public)")
    }
    private func logFailure(_ error: Error, reason: String) {
        let status: Int32
        if case MacAudioPropertyError.status(let code) = error { status = code } else { status = -1 }
        Self.logger.error("⟦mac-auto-pause⟧ failure reason=\(reason, privacy: .public) status=\(status)")
    }
}
