#if os(macOS)
import YourPodsMenuBarKit
import AppKit
import Observation

/// Owns the paid utility presentation without changing the free player or library.
@MainActor @Observable final class MacMenuBarLifecycle {
    private(set) var controller: MenuBarController?
    private let isRunningTests: Bool
    private let make: () -> MenuBarController
    private let cleanup: () -> Void
    private let loginItem: LoginItem?
    private let hotKey: GlobalHotKey?
    private let preferredChord: () -> HotKeyChord
    private let loginEnabled: () -> Bool
    private let persistChord: (HotKeyChord) -> Void
    private let persistLogin: (Bool) -> Void
    private let definitiveRevocation: (Bool) -> Bool
    private var revokedLoginCleared = false
    private var makeLive: (() -> MacMenuBarLiveSource)?
    private var liveSource: MacMenuBarLiveSource?
    private var observesGate = false
    private static weak var active: MacMenuBarLifecycle?
    weak var mainWindow: NSWindow?
    var isMainWindowVisible: Bool {
        mainWindow?.isVisible == true && mainWindow?.isMiniaturized == false && !NSApp.isHidden
    }
    var recreateMainWindow: (() -> Void)?
    var showSettings: (() -> Void)?
    init(isRunningTests: Bool, make: @escaping () -> MenuBarController,
         loginItem: LoginItem? = nil,
         hotKey: GlobalHotKey? = nil, preferredChord: @escaping () -> HotKeyChord = { .default },
         loginEnabled: @escaping () -> Bool = { false },
         persistChord: @escaping (HotKeyChord) -> Void = { _ in },
         persistLogin: @escaping (Bool) -> Void = { _ in },
         definitiveRevocation: @escaping (Bool) -> Bool = { _ in false },
         cleanup: @escaping () -> Void = {}) {
        self.isRunningTests = isRunningTests
        self.make = make
        self.loginItem = loginItem
        self.hotKey = hotKey
        self.preferredChord = preferredChord
        self.loginEnabled = loginEnabled
        self.persistChord = persistChord
        self.persistLogin = persistLogin
        self.definitiveRevocation = definitiveRevocation
        self.cleanup = cleanup
    }
    convenience init(isRunningTests: Bool, player: PlayerManager, podcast: PodcastManager,
                     settings: SettingsManager,
                     definitiveRevocation: @escaping (Bool) -> Bool = { _ in false },
                     cleanup: @escaping () -> Void = {}) {
        self.init(isRunningTests: isRunningTests, make: {
            MenuBarController(state: BarState(), content: PanelContent(), model: PanelModel(),
                settings: settings.menuBarSettings)
        }, loginItem: LoginItem(isRunningTests: isRunningTests), hotKey: GlobalHotKey(),
            preferredChord: { settings.menuBarHotKeyChord },
            loginEnabled: { settings.menuBarLaunchAtLogin },
            persistChord: { settings.menuBarHotKeyChord = $0 },
            persistLogin: { settings.menuBarLaunchAtLogin = $0 },
            definitiveRevocation: definitiveRevocation, cleanup: cleanup)
        makeLive = { [weak self, player, podcast, settings] in
            return MacMenuBarLiveSource(player: player, podcast: podcast, settings: settings,
                openYourPods: { [weak self] in self?.openMainWindow() },
                openSettings: { [weak self] in
                    self?.controller?.closePanel()
                    NSApp.activate(ignoringOtherApps: true)
                    self?.showSettings?()
                })
        }
    }
    func startObserving(gate: MacFeatureGate) {
        guard !isRunningTests, !observesGate else { return }
        observesGate = true
        observeGate(gate)
    }
    private func observeGate(_ gate: MacFeatureGate) {
        withObservationTracking {
            let unlocked = gate.isMacUnlocked
            update(unlocked: unlocked, definitivelyRevoked: definitiveRevocation(unlocked))
        } onChange: { [weak self, weak gate] in
            Task { @MainActor [weak self, weak gate] in
                guard let self, let gate, self.observesGate else { return }
                self.observeGate(gate)
            }
        }
    }
    static func handlePanelActivationIfNeeded() -> Bool {
        guard let active, !active.isRunningTests, let controller = active.controller,
              MacPanelActivationPolicy.isPanelOrigin(opening: controller.isOpeningPanel, keyPanel: controller.isKeyPanel) else { return false }
        active.liveSource?.requestRefocus()
        return true
    }
    /// Brings the one main window forward, opening it only when none exists (it closes the menu bar panel first, which is harmless when
    /// the panel is not showing). For a caller outside the lifecycle, such as Settings' Open Ultra: `openWindow(id: "main")` on the
    /// `WindowGroup` would create a second window beside the open one.
    func raiseMainWindow() {
        openMainWindow()
    }
    private func openMainWindow() {
        controller?.closePanel()
        NSApp.unhide(nil)
        NSApp.activate(ignoringOtherApps: true)
        if let mainWindow { mainWindow.makeKeyAndOrderFront(nil) }
        else { recreateMainWindow?() }
    }
    func update(unlocked: Bool, definitivelyRevoked: Bool = false) {
        guard !isRunningTests else { return }
        if unlocked {
            revokedLoginCleared = false
            guard controller == nil else { return }
            if let makeLive {
                let source = makeLive()
                liveSource = source
                controller = source.controller
                Self.active = self
                source.start()
            } else { controller = make() }
            controller?.restoreVisibility()
            if let hotKey, hotKey.register(preferredChord(), action: { [weak self] in
                self?.controller?.togglePanel()
            }) {
                controller?.setHotKey(hotKey.chord)
            }
            if loginEnabled() { _ = loginItem?.setEnabled(true) }
        } else {
            stop()
            if definitivelyRevoked, !revokedLoginCleared, loginItem?.setEnabled(false) == true {
                revokedLoginCleared = true
            }
        }
    }
    @discardableResult func changeHotKey(_ chord: HotKeyChord) -> Bool {
        guard !isRunningTests, let controller, let hotKey,
              hotKey.register(chord, action: { [weak self] in self?.controller?.togglePanel() }) else { return false }
        controller.setHotKey(hotKey.chord)
        persistChord(chord)
        return true
    }
    /// The system's launch-at-login state, not the saved preference.
    var launchAtLoginStatus: LoginItemStatus { loginItem?.status ?? .notRegistered }
    func openLoginItemsSettings() { loginItem?.openLoginItemsSettings() }
    @discardableResult func setLaunchAtLogin(_ enabled: Bool) -> Bool {
        guard !isRunningTests, controller != nil, loginItem?.setEnabled(enabled) == true else { return false }
        persistLogin(enabled)
        return true
    }
    func stop() {
        hotKey?.unregister()
        guard let controller else { return }
        liveSource?.stop(); liveSource = nil
        if Self.active === self { Self.active = nil }
        controller.invalidate()
        self.controller = nil
        cleanup()
    }
    isolated deinit { stop() }
}

nonisolated enum MacMenuBarRevocationPolicy {
    static func isDefinitive(grant: MacUnlockGrant?, production: MacUnlockRevocation?,
        sandbox: MacUnlockRevocation?, revokedTransactions: [MacUnlockTransactionKey: Date],
        channel: BuildChannel, gateUnlocked: Bool) -> Bool {
        guard !gateUnlocked, let grant else { return false }
        let baseline = MacUnlockPolicy.hasAccess(grant: grant, revocation: nil,
            channel: channel, revokedTransactions: [:])
        guard baseline else { return false }
        let matchingEnvironment = grant.environment == .production ? production :
            grant.environment == .sandbox ? sandbox : nil
        return !MacUnlockPolicy.hasAccess(grant: grant, revocation: matchingEnvironment,
            channel: channel, revokedTransactions: revokedTransactions)
    }
}
#endif

#if os(macOS)
import Foundation

/// Pure attribution and profile decisions for utility-panel activation.
nonisolated enum MacPanelActivationPolicy {
    enum Route: Equatable { case ordinary, none, pull }
    static func isPanelOrigin(opening: Bool, keyPanel: Bool) -> Bool { opening || keyPanel }
    static func route(panelOrigin: Bool, isRunningTests: Bool, eligible: Bool,
                      pipelineInFlight: Bool, coalesced: Bool) -> Route {
        guard !isRunningTests else { return .none }
        guard panelOrigin else { return .ordinary }
        return eligible && !pipelineInFlight && !coalesced ? .pull : .none
    }
}

/// Coalesces the panel and app-delegate requests without touching shared sync policy.
@MainActor final class MacPanelRefocus {
    private let isRunningTests: Bool
    private var task: Task<Void, Never>?
    private var generation = 0
    init(isRunningTests: Bool) { self.isRunningTests = isRunningTests }
    func request(eligible: Bool, pipelineInFlight: Bool, coalesced: Bool,
                 stamp: () -> Void, pull: @escaping @MainActor () async -> Void) {
        guard task == nil, MacPanelActivationPolicy.route(panelOrigin: true,
            isRunningTests: isRunningTests, eligible: eligible,
            pipelineInFlight: pipelineInFlight, coalesced: coalesced) == .pull else { return }
        stamp()
        let token = generation
        task = Task { [weak self] in
            guard !Task.isCancelled else { return }
            await pull()
            guard let self, token == self.generation else { return }
            self.task = nil
        }
    }
    func stop() {
        generation += 1
        task?.cancel()
        task = nil
    }
    isolated deinit { task?.cancel() }
}
#endif
