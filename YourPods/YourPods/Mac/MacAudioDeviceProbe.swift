// YourPods/YourPods/Mac/MacAudioDeviceProbe.swift
import CoreAudio
import Foundation
import os

/// A log-only probe for audio output device changes. Each time one
/// changes, it logs:
/// - the default output device, with its transport type and data source, and whether playback
///   is still running a second later;
/// - whether the default input device is running in any process.
///
/// It changes nothing. It is off unless the app is launched with `-YPAudioDeviceProbe YES`, and it
/// never runs in a test host. Whether reading the input device's state prompts for the microphone
/// or lights its indicator is still an open question, so nobody gets it by default. Device names
/// are logged in the clear: this is an opt-in diagnostic.
@MainActor
final class MacAudioDeviceProbe {
    static let launchArgument = "YPAudioDeviceProbe"
    private static let logger = Logger(subsystem: "com.yourpods", category: "AppLifecycle")
    private static var running: MacAudioDeviceProbe?

    /// Whether this process runs the probe.
    static func isEnabled(requested: Bool, isTestHost: Bool) -> Bool { requested && !isTestHost }

    /// Whether a probe runs in this process. The test host never has one.
    static var isRunning: Bool { running != nil }

    /// A CoreAudio four-character code as text ("bltn"), or its number when it isn't printable.
    static func fourCC(_ code: UInt32) -> String {
        let bytes = [24, 16, 8, 0].map { UInt8((code >> UInt32($0)) & 0xFF) }
        guard bytes.allSatisfy({ (0x20...0x7E).contains($0) }) else { return String(code) }
        return String(decoding: bytes, as: UTF8.self)
    }

    static func outputLine(event: String, device: AudioObjectID, name: String, transport: UInt32?,
                           dataSource: UInt32?, playing: Bool?) -> String {
        "⟦mac-audio⟧ event=\(event) output=\(device) name=\"\(name)\""
            + " transport=\(transport.map(fourCC) ?? "none")"
            + " dataSource=\(dataSource.map(fourCC) ?? "none")"
            + " playing=\(playing.map { String($0) } ?? "unknown")"
    }

    static func inputLine(event: String, device: AudioObjectID, name: String,
                          runningSomewhere: Bool?) -> String {
        "⟦mac-audio⟧ event=\(event) input=\(device) name=\"\(name)\""
            + " runningSomewhere=\(runningSomewhere.map { $0 ? "1" : "0" } ?? "unknown")"
    }

    /// Starts the probe when the launch argument asks for it. Called once, at launch.
    static func startIfRequested(service: BackgroundRefreshService = .shared) {
        guard running == nil else { return }
        let requested = UserDefaults.standard.bool(forKey: launchArgument)
        guard isEnabled(requested: requested, isTestHost: MacForegroundSync.isTestHost) else { return }
        let probe = MacAudioDeviceProbe(service: service)
        running = probe
        probe.start()
    }

    private let service: BackgroundRefreshService
    private var outputDevice: AudioObjectID?
    private var inputDevice: AudioObjectID?
    private var dataSourceListener: AudioObjectPropertyListenerBlock?
    private var runningListener: AudioObjectPropertyListenerBlock?

    private init(service: BackgroundRefreshService) {
        self.service = service
    }

    private func start() {
        Self.logger.info("⟦mac-audio⟧ probe=on")
        let system = AudioObjectID(kAudioObjectSystemObject)
        addListener(system, Self.address(kAudioHardwarePropertyDefaultOutputDevice)) { [weak self] in
            self?.outputChanged(event: "defaultOutputChanged")
        }
        addListener(system, Self.address(kAudioHardwarePropertyDefaultInputDevice)) { [weak self] in
            self?.inputChanged(event: "defaultInputChanged")
        }
        outputChanged(event: "initial")
        inputChanged(event: "initial")
    }

    // MARK: - Output

    private func outputChanged(event: String) {
        let device = Self.defaultDevice(kAudioHardwarePropertyDefaultOutputDevice)
        if device != outputDevice {
            let dataSource = Self.address(kAudioDevicePropertyDataSource, scope: kAudioObjectPropertyScopeOutput)
            if let old = outputDevice, let block = dataSourceListener {
                Self.removeListener(old, dataSource, block)
            }
            outputDevice = device
            dataSourceListener = device.flatMap { new in
                addListener(new, dataSource) { [weak self] in
                    self?.logOutputNowAndAfterASecond(event: "dataSourceChanged")
                }
            }
        }
        logOutputNowAndAfterASecond(event: event)
    }

    /// Logs the output now and again a second later, to see whether playback carries on through the new output.
    private func logOutputNowAndAfterASecond(event: String) {
        logOutput(event: event)
        Task { [weak self] in
            try? await Task.sleep(for: .seconds(1))
            self?.logOutput(event: "\(event)+1s")
        }
    }

    private func logOutput(event: String) {
        guard let device = outputDevice else {
            Self.logger.info("⟦mac-audio⟧ event=\(event, privacy: .public) output=none")
            return
        }
        let line = Self.outputLine(
            event: event, device: device, name: Self.name(of: device),
            transport: Self.readUInt32(device, Self.address(kAudioDevicePropertyTransportType)),
            dataSource: Self.readUInt32(device, Self.address(kAudioDevicePropertyDataSource,
                                                             scope: kAudioObjectPropertyScopeOutput)),
            playing: service.audioManager?.isPlaying)
        Self.logger.info("\(line, privacy: .public)")
    }

    // MARK: - Input

    private func inputChanged(event: String) {
        let device = Self.defaultDevice(kAudioHardwarePropertyDefaultInputDevice)
        if device != inputDevice {
            let running = Self.address(kAudioDevicePropertyDeviceIsRunningSomewhere)
            if let old = inputDevice, let block = runningListener {
                Self.removeListener(old, running, block)
            }
            inputDevice = device
            runningListener = device.flatMap { new in
                addListener(new, running) { [weak self] in self?.logInput(event: "runningChanged") }
            }
        }
        logInput(event: event)
    }

    private func logInput(event: String) {
        guard let device = inputDevice else {
            Self.logger.info("⟦mac-audio⟧ event=\(event, privacy: .public) input=none")
            return
        }
        let running = Self.readUInt32(device, Self.address(kAudioDevicePropertyDeviceIsRunningSomewhere))
            .map { $0 != 0 }
        let line = Self.inputLine(event: event, device: device, name: Self.name(of: device),
                                  runningSomewhere: running)
        Self.logger.info("\(line, privacy: .public)")
    }

    // MARK: - CoreAudio

    /// Registers `handler` for one property. The block isn't Sendable in the SDK, so it is a
    /// `@Sendable` closure that hops with `performOnMainActor`.
    @discardableResult
    private func addListener(_ object: AudioObjectID, _ address: AudioObjectPropertyAddress,
                             _ handler: @escaping @MainActor @Sendable () -> Void) -> AudioObjectPropertyListenerBlock? {
        var address = address
        let block: AudioObjectPropertyListenerBlock = { @Sendable _, _ in
            performOnMainActor { handler() }
        }
        let status = AudioObjectAddPropertyListenerBlock(object, &address, DispatchQueue.main, block)
        guard status == noErr else {
            Self.logger.error("⟦mac-audio⟧ listener=failed selector=\(Self.fourCC(address.mSelector), privacy: .public) status=\(status)")
            return nil
        }
        return block
    }

    private static func removeListener(_ object: AudioObjectID, _ address: AudioObjectPropertyAddress,
                                       _ block: @escaping AudioObjectPropertyListenerBlock) {
        var address = address
        AudioObjectRemovePropertyListenerBlock(object, &address, DispatchQueue.main, block)
    }

    private static func address(_ selector: AudioObjectPropertySelector,
                                scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal)
        -> AudioObjectPropertyAddress {
        AudioObjectPropertyAddress(mSelector: selector, mScope: scope, mElement: kAudioObjectPropertyElementMain)
    }

    private static func readUInt32(_ object: AudioObjectID, _ address: AudioObjectPropertyAddress) -> UInt32? {
        var address = address
        var value: UInt32 = 0
        var size = UInt32(MemoryLayout<UInt32>.size)
        let status = AudioObjectGetPropertyData(object, &address, 0, nil, &size, &value)
        return status == noErr ? value : nil
    }

    private static func defaultDevice(_ selector: AudioObjectPropertySelector) -> AudioObjectID? {
        guard let device = readUInt32(AudioObjectID(kAudioObjectSystemObject), address(selector)),
              device != kAudioObjectUnknown else { return nil }
        return device
    }

    private static func name(of device: AudioObjectID) -> String {
        var addr = address(kAudioObjectPropertyName)
        var name: Unmanaged<CFString>?
        var size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        let status = withUnsafeMutablePointer(to: &name) {
            AudioObjectGetPropertyData(device, &addr, 0, nil, &size, $0)
        }
        guard status == noErr, let name else { return "?" }
        return name.takeRetainedValue() as String
    }
}
