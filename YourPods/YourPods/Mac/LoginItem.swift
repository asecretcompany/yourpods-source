#if os(macOS)
import Foundation
import ServiceManagement
import os

/// What the system reports for the login item, never a saved preference.
enum LoginItemStatus: Equatable, Sendable { case enabled, notRegistered, requiresApproval, notFound }

/// Pure decisions about the login item, kept apart from SMAppService so they can be tested.
enum LoginItemPolicy {
    enum Action: Equatable { case register, unregister, none }

    /// `.requiresApproval` means the item is registered but the user has not allowed it (or switched it off in
    /// System Settings). Registering again changes nothing, so it is left alone rather than fought.
    static func action(enabling: Bool, status: LoginItemStatus) -> Action {
        if enabling { return status == .notRegistered || status == .notFound ? .register : .none }
        return status == .notRegistered ? .none : .unregister
    }

    /// Whether the system now reports the state that was asked for. Pending approval is not enabled.
    static func isSatisfied(enabling: Bool, status: LoginItemStatus) -> Bool {
        enabling ? status == .enabled : status == .notRegistered || status == .notFound
    }
}

@MainActor protocol LoginItemServicing {
    /// The system's current state, read fresh on every access.
    var status: LoginItemStatus { get }
    func setEnabled(_ enabled: Bool) throws
    /// Opens System Settings at Login Items, where the user can approve the item.
    func openLoginItemsSettings()
}

@MainActor final class MainAppLoginService: LoginItemServicing {
    private static var isTestHost: Bool { NSClassFromString("XCTestCase") != nil }

    var status: LoginItemStatus {
        guard !Self.isTestHost else { return .notRegistered }
        switch SMAppService.mainApp.status {
        case .enabled: return .enabled
        case .requiresApproval: return .requiresApproval
        case .notFound: return .notFound
        case .notRegistered: return .notRegistered
        @unknown default: return .notFound
        }
    }
    func setEnabled(_ enabled: Bool) throws {
        guard !Self.isTestHost else { return }
        switch LoginItemPolicy.action(enabling: enabled, status: status) {
        case .register: try SMAppService.mainApp.register()
        case .unregister: try SMAppService.mainApp.unregister()
        case .none: break
        }
    }
    func openLoginItemsSettings() {
        guard !Self.isTestHost else { return }
        SMAppService.openSystemSettingsLoginItems()
    }
}

/// App-owned optional launch-at-login action. The caller owns the unlocked policy.
@MainActor final class LoginItem {
    private static let log = Logger(subsystem: "com.yourpods", category: "menu-login")
    private let isRunningTests: Bool
    private let service: any LoginItemServicing
    init(isRunningTests: Bool, service: any LoginItemServicing = MainAppLoginService()) {
        self.isRunningTests = isRunningTests
        self.service = service
    }
    /// What the system reports now. The test host always reads "not registered".
    var status: LoginItemStatus { isRunningTests ? .notRegistered : service.status }
    func openLoginItemsSettings() {
        guard !isRunningTests else { return }
        service.openLoginItemsSettings()
    }
    /// True only when the system reports the requested state afterwards: a login item that still
    /// needs the user's approval is not enabled.
    @discardableResult func setEnabled(_ enabled: Bool) -> Bool {
        guard !isRunningTests else { return false }
        do {
            try service.setEnabled(enabled)
        } catch {
            Self.log.error("Could not update launch at login: \(error.localizedDescription, privacy: .public)")
            return false
        }
        let status = service.status
        guard LoginItemPolicy.isSatisfied(enabling: enabled, status: status) else {
            Self.log.notice("Launch at login not \(enabled ? "enabled" : "disabled", privacy: .public); system status is \(String(describing: status), privacy: .public)")
            return false
        }
        return true
    }
}
#endif
