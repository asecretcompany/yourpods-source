import XCTest
@testable import YourPods
import YourPodsMenuBarKit
import Carbon.HIToolbox
import Observation

@MainActor final class HotKeyWiringTests: XCTestCase {
    func test_hostBlocksInitializationAndUserRequestedLoginActions() {
        let fake = FakeLoginService()
        let login = LoginItem(isRunningTests: true, service: fake)
        XCTAssertFalse(login.setEnabled(true))
        XCTAssertFalse(login.setEnabled(false))
        XCTAssertTrue(fake.requests.isEmpty)
    }
    func test_unlockedLoginActionCanEnableAndDisableThroughInjectedService() {
        let fake = FakeLoginService()
        let login = LoginItem(isRunningTests: false, service: fake)
        XCTAssertTrue(login.setEnabled(true))
        XCTAssertTrue(login.setEnabled(false))
        XCTAssertEqual(fake.requests, [true, false])
    }
    // macshell-7: .requiresApproval is registered-but-not-running, so it is never "enabled".
    func test_loginPolicyRegistersOnlyWhatIsMissingAndNeverCountsPendingApprovalAsEnabled() {
        typealias Row = (Bool, LoginItemStatus, LoginItemPolicy.Action, Bool)
        let rows: [Row] = [
            (true, .notRegistered, .register, false), (true, .notFound, .register, false),
            (true, .enabled, .none, true), (true, .requiresApproval, .none, false),
            (false, .notRegistered, .none, true), (false, .notFound, .unregister, true),
            (false, .enabled, .unregister, false), (false, .requiresApproval, .unregister, false),
        ]
        for (enabling, status, action, satisfied) in rows {
            XCTAssertEqual(LoginItemPolicy.action(enabling: enabling, status: status), action, "\(enabling) \(status)")
            XCTAssertEqual(LoginItemPolicy.isSatisfied(enabling: enabling, status: status), satisfied, "\(enabling) \(status)")
        }
    }
    func test_enablingThatLeavesApprovalPendingIsNotSuccessAndTheStatusIsTheSystems() {
        let fake = FakeLoginService(); fake.enableOutcome = .requiresApproval
        let login = LoginItem(isRunningTests: false, service: fake)
        XCTAssertFalse(login.setEnabled(true))
        XCTAssertEqual(login.status, .requiresApproval)
        XCTAssertTrue(login.setEnabled(false))
        XCTAssertEqual(login.status, .notRegistered)
    }
    func test_pendingApprovalIsNotPersistedAndSettingsCanBeOpenedOnlyOutsideTheHost() {
        let service = FakeLoginService(); service.enableOutcome = .requiresApproval
        var persisted: [Bool] = []
        let lifecycle = makeLifecycle(login: LoginItem(isRunningTests: false, service: service),
            persistLogin: { persisted.append($0) })
        lifecycle.update(unlocked: true)
        XCTAssertEqual(lifecycle.launchAtLoginStatus, .notRegistered)
        XCTAssertFalse(lifecycle.setLaunchAtLogin(true))
        XCTAssertTrue(persisted.isEmpty)
        XCTAssertEqual(lifecycle.launchAtLoginStatus, .requiresApproval)
        lifecycle.openLoginItemsSettings()
        XCTAssertEqual(service.settingsOpened, 1)
        lifecycle.stop()
        let hosted = FakeLoginService()
        let hostLifecycle = makeLifecycle(isRunningTests: true, login: LoginItem(isRunningTests: true, service: hosted))
        hostLifecycle.openLoginItemsSettings()
        XCTAssertEqual(hosted.settingsOpened, 0)
    }
    func test_matchingVerifiedRefundWithoutEffectiveAccessIsDefinitive() {
        let date = Date(timeIntervalSince1970: 100)
        let grant = MacUnlockGrant(productID: MacUnlockPolicy.macUnlockProductID,
            purchaseDate: date, observedAt: date, environment: .production,
            verification: .verified, storeTransactionID: "101")
        let refund = MacUnlockRevocation(transactionID: "101", revocationDate: date.addingTimeInterval(10))
        XCTAssertTrue(MacMenuBarRevocationPolicy.isDefinitive(grant: grant, production: refund,
            sandbox: nil, revokedTransactions: [:], channel: .appStore, gateUnlocked: false))
        XCTAssertFalse(MacMenuBarRevocationPolicy.isDefinitive(grant: grant, production: refund,
            sandbox: nil, revokedTransactions: [:], channel: .appStore, gateUnlocked: true))
        XCTAssertFalse(MacMenuBarRevocationPolicy.isDefinitive(grant: grant, production: nil,
            sandbox: nil, revokedTransactions: [:], channel: .appStore, gateUnlocked: false))
    }
    func test_unrelatedOrDifferentEnvironmentRefundIsNotDefinitive() {
        let date = Date(timeIntervalSince1970: 100)
        let grant = MacUnlockGrant(productID: MacUnlockPolicy.macUnlockProductID,
            purchaseDate: date, observedAt: date, environment: .production,
            verification: .verified, storeTransactionID: "101")
        for refund in [MacUnlockRevocation(transactionID: "102", revocationDate: date.addingTimeInterval(10)),
                       MacUnlockRevocation(transactionID: "101", revocationDate: date.addingTimeInterval(10), environment: .sandbox)] {
            XCTAssertFalse(MacMenuBarRevocationPolicy.isDefinitive(grant: grant, production: refund,
                sandbox: nil, revokedTransactions: [:], channel: .appStore, gateUnlocked: false))
        }
        XCTAssertFalse(MacMenuBarRevocationPolicy.isDefinitive(grant: nil, production: nil,
            sandbox: nil, revokedTransactions: [:], channel: .unknown, gateUnlocked: false))
        XCTAssertFalse(MacMenuBarRevocationPolicy.isDefinitive(grant: grant, production: nil,
            sandbox: nil, revokedTransactions: [:], channel: .unknown, gateUnlocked: false))
    }
    func test_retainedTransactionMapDistinguishesMatchingAndUnrelatedRefunds() {
        let date = Date(timeIntervalSince1970: 100)
        let grant = MacUnlockGrant(productID: MacUnlockPolicy.macUnlockProductID,
            purchaseDate: date, observedAt: date, environment: .production,
            verification: .verified, storeTransactionID: "101")
        let matching = MacUnlockTransactionKey(transactionID: "101", environment: .production)!
        let unrelated = MacUnlockTransactionKey(transactionID: "102", environment: .production)!
        XCTAssertTrue(MacMenuBarRevocationPolicy.isDefinitive(grant: grant, production: nil,
            sandbox: nil, revokedTransactions: [matching: date], channel: .appStore, gateUnlocked: false))
        XCTAssertFalse(MacMenuBarRevocationPolicy.isDefinitive(grant: grant, production: nil,
            sandbox: nil, revokedTransactions: [unrelated: date], channel: .appStore, gateUnlocked: false))
    }
    func test_legacyRefundDateDoesNotRevokeLaterRepurchaseOrDisallowedSandbox() {
        let refund = MacUnlockRevocation(transactionID: "bad", revocationDate: Date(timeIntervalSince1970: 100))
        func grant(_ date: TimeInterval, environment: StoreEnvironment) -> MacUnlockGrant {
            MacUnlockGrant(productID: MacUnlockPolicy.macUnlockProductID,
                purchaseDate: Date(timeIntervalSince1970: date), observedAt: Date(timeIntervalSince1970: date),
                environment: environment, verification: .verified)
        }
        XCTAssertTrue(MacMenuBarRevocationPolicy.isDefinitive(grant: grant(90, environment: .production),
            production: refund, sandbox: nil, revokedTransactions: [:], channel: .appStore, gateUnlocked: false))
        XCTAssertFalse(MacMenuBarRevocationPolicy.isDefinitive(grant: grant(110, environment: .production),
            production: refund, sandbox: nil, revokedTransactions: [:], channel: .appStore, gateUnlocked: false))
        XCTAssertFalse(MacMenuBarRevocationPolicy.isDefinitive(grant: grant(90, environment: .sandbox),
            production: nil, sandbox: MacUnlockRevocation(transactionID: "bad", revocationDate: refund.revocationDate, environment: .sandbox),
            revokedTransactions: [:], channel: .appStore, gateUnlocked: false))
    }
    func test_verifiedRevocationClearsPriorLoginWithoutCreatingController() {
        let fake = FakeLoginService()
        let login = LoginItem(isRunningTests: false, service: fake)
        let lifecycle = MacMenuBarLifecycle(isRunningTests: false, make: {
            MenuBarController(state: BarState(), content: PanelContent(), model: PanelModel(), settings: AppSettings())
        }, loginItem: login)
        lifecycle.update(unlocked: false, definitivelyRevoked: true)
        XCTAssertNil(lifecycle.controller)
        XCTAssertEqual(fake.requests, [false])
    }
    func test_failedDefinitiveUnregisterRetriesWithoutCreatingController() {
        let fake = FakeLoginService()
        fake.failNext = true
        let lifecycle = MacMenuBarLifecycle(isRunningTests: false, make: {
            MenuBarController(state: BarState(), content: PanelContent(), model: PanelModel(), settings: AppSettings())
        }, loginItem: LoginItem(isRunningTests: false, service: fake))
        lifecycle.update(unlocked: false, definitivelyRevoked: true)
        XCTAssertNil(lifecycle.controller)
        XCTAssertEqual(fake.requests, [false])
        lifecycle.update(unlocked: false, definitivelyRevoked: true)
        XCTAssertNil(lifecycle.controller)
        XCTAssertEqual(fake.requests, [false, false])
        lifecycle.update(unlocked: false, definitivelyRevoked: true)
        XCTAssertEqual(fake.requests, [false, false])
    }
    func test_observesVerifiedRevocationWhileGateRemainsLocked() async {
        let refund = FakeRefundFlag()
        let service = FakeLoginService()
        let notice = expectation(description: "cleared prior login")
        service.onRequest = { enabled in if !enabled { notice.fulfill() } }
        let lifecycle = MacMenuBarLifecycle(isRunningTests: false, make: {
            MenuBarController(state: BarState(), content: PanelContent(), model: PanelModel(), settings: AppSettings())
        }, loginItem: LoginItem(isRunningTests: false, service: service),
           definitiveRevocation: { _ in refund.confirmed })
        let gate = MacFeatureGate(provider: FakeLockedMacProvider(), debugOverride: false, isRunningTests: false)
        lifecycle.startObserving(gate: gate)
        XCTAssertTrue(service.requests.isEmpty)
        refund.confirmed = true
        await fulfillment(of: [notice], timeout: 2)
        XCTAssertEqual(service.requests, [false])
        XCTAssertNil(lifecycle.controller)
    }
    func test_unlockedLifecycleRegistersShortcutButDefaultLoginStaysOff() {
        let registrar = FakeHotKeyRegistrar()
        let hotKey = GlobalHotKey(registrar: registrar)
        let service = FakeLoginService()
        let lifecycle = makeLifecycle(hotKey: hotKey, login: LoginItem(isRunningTests: false, service: service))
        lifecycle.update(unlocked: true)
        XCTAssertEqual(registrar.registered.count, 1)
        XCTAssertEqual(lifecycle.controller?.model.hotKeyDisplay, HotKeyChord.default.displayString)
        XCTAssertTrue(service.requests.isEmpty)
        lifecycle.stop()
        XCTAssertTrue(registrar.registered.isEmpty)
        XCTAssertTrue(service.requests.isEmpty)
    }
    func test_failedUserRebindKeepsHeldAndPersistedShortcut() {
        let registrar = FakeHotKeyRegistrar()
        let hotKey = GlobalHotKey(registrar: registrar)
        var persisted: [HotKeyChord] = []
        let lifecycle = makeLifecycle(hotKey: hotKey, persistChord: { persisted.append($0) })
        lifecycle.update(unlocked: true)
        registrar.failNext = true
        let candidate = HotKeyChord(keyCode: UInt16(kVK_ANSI_K), modifiers: [.command, .shift])
        XCTAssertFalse(lifecycle.changeHotKey(candidate))
        XCTAssertEqual(lifecycle.controller?.model.hotKeyDisplay, HotKeyChord.default.displayString)
        XCTAssertEqual(registrar.registered.count, 1)
        XCTAssertTrue(persisted.isEmpty)
        lifecycle.stop()
    }
    func test_unlockedLoginRequestPersistsOnlyAfterServiceSuccess() {
        let service = FakeLoginService()
        service.failNext = true
        var persisted: [Bool] = []
        let lifecycle = makeLifecycle(login: LoginItem(isRunningTests: false, service: service),
            persistLogin: { persisted.append($0) })
        lifecycle.update(unlocked: true)
        XCTAssertFalse(lifecycle.setLaunchAtLogin(true))
        XCTAssertEqual(service.requests, [true])
        XCTAssertTrue(persisted.isEmpty)
        XCTAssertTrue(lifecycle.setLaunchAtLogin(true))
        XCTAssertEqual(service.requests, [true, true])
        XCTAssertEqual(persisted, [true])
        lifecycle.stop()
    }
    func test_revocationUnregistersHotKeyAndPriorLogin() {
        let registrar = FakeHotKeyRegistrar()
        let service = FakeLoginService()
        let lifecycle = makeLifecycle(hotKey: GlobalHotKey(registrar: registrar),
            login: LoginItem(isRunningTests: false, service: service), loginEnabled: { true })
        lifecycle.update(unlocked: true)
        XCTAssertEqual(service.requests, [true])
        lifecycle.update(unlocked: false, definitivelyRevoked: true)
        XCTAssertTrue(registrar.registered.isEmpty)
        XCTAssertEqual(service.requests, [true, false])
        XCTAssertNil(lifecycle.controller)
    }
    func test_ordinaryStopReleasesHotKeyButPreservesEnabledLoginForNextLaunch() {
        let registrar = FakeHotKeyRegistrar()
        let service = FakeLoginService()
        let lifecycle = makeLifecycle(hotKey: GlobalHotKey(registrar: registrar),
            login: LoginItem(isRunningTests: false, service: service), loginEnabled: { true })
        lifecycle.update(unlocked: true)
        lifecycle.stop()
        XCTAssertTrue(registrar.registered.isEmpty)
        XCTAssertEqual(service.requests, [true])
    }
    func test_hostSuppressesShortcutAndLoginInitializationAndUserRequests() {
        let registrar = FakeHotKeyRegistrar()
        let service = FakeLoginService()
        let lifecycle = makeLifecycle(isRunningTests: true, hotKey: GlobalHotKey(registrar: registrar),
            login: LoginItem(isRunningTests: true, service: service), loginEnabled: { true })
        lifecycle.update(unlocked: true)
        XCTAssertFalse(lifecycle.changeHotKey(.default))
        XCTAssertFalse(lifecycle.setLaunchAtLogin(true))
        XCTAssertTrue(registrar.registered.isEmpty)
        XCTAssertTrue(service.requests.isEmpty)
    }
    private func makeLifecycle(isRunningTests: Bool = false, hotKey: GlobalHotKey? = nil,
        login: LoginItem? = nil, loginEnabled: @escaping () -> Bool = { false },
        persistChord: @escaping (HotKeyChord) -> Void = { _ in },
        persistLogin: @escaping (Bool) -> Void = { _ in }) -> MacMenuBarLifecycle {
        MacMenuBarLifecycle(isRunningTests: isRunningTests, make: {
            MenuBarController(state: BarState(), content: PanelContent(), model: PanelModel(), settings: AppSettings())
        }, loginItem: login, hotKey: hotKey, loginEnabled: loginEnabled,
            persistChord: persistChord, persistLogin: persistLogin)
    }
}

@MainActor private final class FakeLoginService: LoginItemServicing {
    var requests: [Bool] = []
    var onRequest: ((Bool) -> Void)?
    var failNext = false
    /// The state the system reports; enabling leaves it at `enableOutcome` (.requiresApproval when macOS wants consent).
    var status: LoginItemStatus = .notRegistered
    var enableOutcome: LoginItemStatus = .enabled
    var settingsOpened = 0
    enum Failure: Error { case oneShot }
    func setEnabled(_ enabled: Bool) throws {
        requests.append(enabled)
        onRequest?(enabled)
        if failNext { failNext = false; throw Failure.oneShot }
        status = enabled ? enableOutcome : .notRegistered
    }
    func openLoginItemsSettings() { settingsOpened += 1 }
}

@MainActor @Observable private final class FakeRefundFlag { var confirmed = false }
@MainActor private final class FakeLockedMacProvider: MacUnlockStateProviding {
    var macUnlocked: Bool { false }
    var channel: BuildChannel { .appStore }
}

@MainActor private final class FakeHotKeyRegistrar: CarbonHotKeyRegistering {
    var registered: [UInt32: HotKeyChord] = [:]
    var failNext = false
    func register(_ chord: HotKeyChord, id: UInt32, handler: @escaping @MainActor () -> Void) -> Bool {
        if failNext { failNext = false; return false }
        registered[id] = chord
        return true
    }
    func unregister(id: UInt32) { registered[id] = nil }
}
