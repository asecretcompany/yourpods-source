import AppKit
import Darwin
import Foundation
import MachO
import Security

/// Resolves the exact signed app and independently sandboxed helper in one installation.
public struct AgentTransportConfiguration: Sendable {
    private static let team = AgentCodeSigning.team
    private static let helperFileName = "yourpods-mcp"
    private static let fixtureEnabledKey = "YourPodsMCPFixtureEnabled"
    private static let authorizationFixtureKey = "YourPodsMCPAuthorizationFixture"
    private static let productionAppID = "com.asecretcompany.yourpods"
    private static let productionHelperID = "com.asecretcompany.yourpods.mcp"
    private static let productionGroup = "8J4A664WXB.ypmcp"

    let endpoint: SocketEndpoint
    fileprivate let bundleURL: URL
    fileprivate let app: PeerIdentity
    let wakePath: String
    fileprivate let helper: PeerIdentity
    public let isAuthorizationFixture: Bool
    public let launchSnapshotFile: AgentLaunchSnapshotFile
    private let paired: Bool

    public var buildIdentity: String { app.hash }
    public var helperURL: URL { helper.executable }

    public func consumeFixtureBackgroundLaunch() -> Bool { consumeBackgroundLaunch() }

    public func consumeBackgroundLaunch() -> Bool {
        FixtureWakeLease.isActive(
            path: wakePath, target: app.wakeTarget, now: ProcessInfo.processInfo.systemUptime
        ) { helper.matches(processIdentifier: $0) }
    }

    public static func fixtureForApp(bundle: Bundle) throws -> Self? {
        // Avoid scanning the production app bundle on ordinary startup. This early
        // read can only deny fixture mode. Enabling it requires the signed metadata.
        guard bundle.object(forInfoDictionaryKey: fixtureEnabledKey) as? Bool == true else { return nil }
        guard let result = try resolve(bundleURL: bundle.bundleURL, role: .app, paired: false) else { return nil }
        guard try executableURL() == result.app.executable else { throw AgentTransportError.invalidConfiguration }
        return result
    }

    public static func fixtureForEmbeddedHelper() throws -> Self? {
        let runningHelper = try executableURL()
        let bundleURL = runningHelper.deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
        guard runningHelper == embeddedHelper(in: bundleURL),
              let bundle = Bundle(url: bundleURL),
              bundle.object(forInfoDictionaryKey: fixtureEnabledKey) as? Bool == true else { return nil }
        guard let result = try resolve(bundleURL: bundleURL, role: .helper, paired: false) else { return nil }
        guard runningHelper == result.helper.executable else { throw AgentTransportError.invalidConfiguration }
        return result
    }

    public static func productionForApp(bundle: Bundle) throws -> Self? {
        guard bundle.bundleIdentifier == productionAppID
               || bundle.object(forInfoDictionaryKey: authorizationFixtureKey) as? Bool == true else { return nil }
        guard let result = try resolve(bundleURL: bundle.bundleURL, role: .app, paired: true) else { return nil }
        guard try executableURL() == result.app.executable else { throw AgentTransportError.invalidConfiguration }
        return result
    }

    public static func productionForEmbeddedHelper() throws -> Self? {
        let runningHelper = try executableURL()
        let bundleURL = runningHelper.deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
        guard runningHelper == embeddedHelper(in: bundleURL), Bundle(url: bundleURL) != nil else { return nil }
        guard let result = try resolve(bundleURL: bundleURL, role: .helper, paired: true) else { return nil }
        guard runningHelper == result.helper.executable else { throw AgentTransportError.invalidConfiguration }
        return result
    }

    public static func isSignedAuthorizationFixture(bundle: Bundle) -> Bool {
        guard bundle.object(forInfoDictionaryKey: authorizationFixtureKey) as? Bool == true,
              let install = try? signedInstall(bundleURL: canonical(bundle.bundleURL), paired: true),
              install.authorizationFixture,
              let running = try? executableURL() else { return false }
        return install.app.executable == running
    }

    public func makeListener(
        handler: @escaping @Sendable (AgentOperation, AgentCredential, ContinuousClock.Instant) async -> AgentOperationResult
    ) -> AgentSocketListener {
        AgentSocketListener(endpoint: endpoint, wireHandler: { request, deadline in
            guard paired, case .authorized(let envelope) = request,
                  let credential = envelope.credential,
                  envelope.operation.hasValidToolName else { return .operation(.failure(.unavailable)) }
            return .operation(await handler(envelope.operation, credential, deadline))
        })
    }

    private enum Role {
        case app
        case helper
    }

    private struct SignedInstall {
        let app: PeerIdentity
        let helper: PeerIdentity
        let group: String
        let authorizationFixture: Bool
    }

    private static func resolve(bundleURL: URL, role: Role, paired: Bool) throws -> Self? {
        let bundleURL = canonical(bundleURL)
        guard let install = try signedInstall(bundleURL: bundleURL, paired: paired),
              let container = FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: install.group) else {
            return nil
        }
        let peer = role == .app ? install.helper : install.app
        let endpoint = try SocketEndpoint(path: container.appendingPathComponent("s").path) {
            try peer.authenticate(socket: $0)
        }
        return Self(
            endpoint: endpoint,
            bundleURL: bundleURL,
            app: install.app,
            wakePath: container.appendingPathComponent("w").path,
            helper: install.helper,
            isAuthorizationFixture: install.authorizationFixture,
            launchSnapshotFile: AgentLaunchSnapshotFile(
                url: canonical(container).appendingPathComponent("p")
            ),
            paired: paired
        )
    }

    private static func signedInstall(bundleURL: URL, paired: Bool) throws -> SignedInstall? {
        let appCode = try staticCode(at: bundleURL)
        let appInfo = try AgentCodeSigning.validate(appCode)
        guard let info = appInfo[kSecCodeInfoPList as String] as? [String: Any] else { return nil }
        let fixture = info[fixtureEnabledKey] as? Bool == true
        let authorizationFixture = info[authorizationFixtureKey] as? Bool == true
        guard !(authorizationFixture && !fixture) else { throw refusal("authorization fixture without fixture") }

        let appIdentifier: String
        let helperIdentifier: String
        let group: String
        if fixture {
            guard paired == authorizationFixture else { return nil }
            guard let fixtureApp = fixtureIdentifier(info["YourPodsMCPFixtureAppIdentifier"]),
                  let fixtureHelper = fixtureIdentifier(info["YourPodsMCPFixtureHelperIdentifier"]),
                  fixtureApp.lowercased() != productionAppID,
                  fixtureHelper.lowercased() != productionHelperID,
                  fixtureApp != fixtureHelper,
                  let fixtureGroup = fixtureIdentifier(info["YourPodsMCPFixtureGroupIdentifier"]),
                  fixtureGroup.hasPrefix(team + "."),
                  !isProductionGroup(fixtureGroup) else { throw refusal("fixture identifiers") }
            appIdentifier = fixtureApp
            helperIdentifier = fixtureHelper
            group = fixtureGroup
        } else {
            guard paired else { return nil }
            appIdentifier = productionAppID
            helperIdentifier = productionHelperID
            group = productionGroup
        }

        let helperURL = embeddedHelper(in: bundleURL)
        guard canonical(helperURL) == helperURL else { throw refusal("helper path is not canonical") }
        guard let app = try? PeerIdentity(info: appInfo, identifier: appIdentifier) else {
            throw refusal("app signing identifier")
        }
        let helperCode = try staticCode(at: helperURL)
        let helperInfo = try AgentCodeSigning.validate(helperCode, identifier: helperIdentifier)
        guard let helper = try? PeerIdentity(info: helperInfo, identifier: helperIdentifier) else {
            throw refusal("helper signing identifier")
        }
        guard info["CFBundleIdentifier"] as? String == appIdentifier else { throw refusal("app bundle identifier") }
        guard helper.executable == helperURL,
              app.executable.deletingLastPathComponent() == helperURL.deletingLastPathComponent() else {
            throw refusal("helper location")
        }
        guard let appGroups = permittedGroups(in: appInfo) else { throw refusal("app sandbox or app groups") }
        guard appGroups.contains(group) else { throw refusal("app group") }
        guard !fixture || !appGroups.contains(where: isProductionGroup) else { throw refusal("fixture app group") }
        guard permittedGroups(in: helperInfo) == [group] else { throw refusal("helper sandbox or app groups") }
        return .init(app: app, helper: helper, group: group, authorizationFixture: authorizationFixture)
    }

    /// Every refusal throws the same error, so the log names the check that refused.
    private static func refusal(_ check: StaticString) -> AgentTransportError {
        AgentCodeSigning.logger.error("⟦agent⟧ install refused: \(String(describing: check), privacy: .public)")
        return .invalidConfiguration
    }

    private static func fixtureIdentifier(_ value: Any?) -> String? {
        guard let identifier = value as? String, !identifier.isEmpty,
              identifier.utf8.allSatisfy({
                  (48...57).contains($0) || (65...90).contains($0) || (97...122).contains($0)
                      || $0 == 45 || $0 == 46
              }) else { return nil }
        return identifier
    }

    private static func embeddedHelper(in app: URL) -> URL {
        app.appendingPathComponent("Contents/MacOS").appendingPathComponent(helperFileName)
    }

    private static func isProductionGroup(_ group: String) -> Bool {
        switch group.lowercased() {
        case "group.com.asecretcompany.yourpods", "group.com.asecretcompany.yourpods.watch",
             "group.com.yourpods", "8j4a664wxb.ypmcp":
            true
        default:
            false
        }
    }

    private static func permittedGroups(in signingInfo: [String: Any]) -> [String]? {
        guard let entitlements = signingInfo[kSecCodeInfoEntitlementsDict as String] as? [String: Any],
              entitlements["com.apple.security.app-sandbox"] as? Bool == true,
              entitlements["com.apple.security.inherit"] == nil,
              let groups = entitlements["com.apple.security.application-groups"] as? [String] else { return nil }
        return groups
    }
}

public struct AgentFixtureClient: Sendable {
    private let configuration: AgentTransportConfiguration

    public init(configuration: AgentTransportConfiguration) {
        self.configuration = configuration
    }

    public func getNowPlaying() async throws -> AgentNowPlaying {
        let client = SocketClient(endpoint: configuration.endpoint)
        let deadline = ContinuousClock.now + .seconds(10)
        var wakeLease: FixtureWakeLease?
        defer { wakeLease?.release() }
        try await waitForFixtureReadiness(until: deadline) { attemptDeadline in
            try await client.request(.readiness, deadline: attemptDeadline)
        } onMissing: {
            if wakeLease == nil,
               let lease = try FixtureWakeLease.acquire(path: configuration.wakePath) {
                wakeLease = lease
                try await configuration.launchIfNeeded(lease: lease)
            }
        }
        wakeLease?.release()
        wakeLease = nil
        // A call is never retried after dispatch, even if its acknowledgement is lost.
        let response = try await client.request(.getNowPlaying, deadline: deadline)
        guard case .nowPlaying(let state) = response else { throw AgentTransportError.invalidFrame }
        return state
    }

}

extension AgentTransportConfiguration {
    @MainActor
    func launchIfNeeded(lease: FixtureWakeLease, recheck: () throws -> Void = {}) throws {
        try Task.checkCancellation()
        if try Self.alreadyRunning(app) { return }
        try app.verify(at: bundleURL)
        // Rechecking after signature verification closes the ordinary-launch race
        // as far as Launch Services' known app state can establish.
        if try Self.alreadyRunning(app) { return }
        try Task.checkCancellation()
        try recheck()
        try lease.publish(target: app.wakeTarget,
                          now: ProcessInfo.processInfo.systemUptime, pid: getpid())
        let launch = NSWorkspace.OpenConfiguration()
        launch.activates = false
        launch.createsNewApplicationInstance = false
        launch.allowsRunningApplicationSubstitution = false
        launch.promptsUserIfNeeded = false
        // Sandboxed callers cannot pass launch environment or arguments.
        NSWorkspace.shared.openApplication(at: bundleURL, configuration: launch) { _, error in
            if error != nil { lease.release() }
        }
    }

    @MainActor
    private static func alreadyRunning(_ expected: PeerIdentity) throws -> Bool {
        let running = NSRunningApplication.runningApplications(withBundleIdentifier: expected.identifier)
            .filter { !$0.isTerminated }
        if running.contains(where: { expected.matches(processIdentifier: $0.processIdentifier) }) {
            return true
        }
        // Launch Services may reuse another installed copy with the same identifier.
        // Fail before opening when it cannot be verified as the enclosing install.
        guard running.isEmpty else { throw AgentTransportError.peerRejected }
        return false
    }
}

private struct PeerIdentity: Sendable {
    let identifier: String
    let hash: String
    let executable: URL

    var wakeTarget: FixtureWakeLease.Target {
        .init(executablePath: executable.path, codeHash: hash)
    }

    init(info: [String: Any], identifier: String) throws {
        guard info[kSecCodeInfoIdentifier as String] as? String == identifier,
              let file = info[kSecCodeInfoMainExecutable as String] as? URL,
              let cdHash = info[kSecCodeInfoUnique as String] as? Data,
              !cdHash.isEmpty else { throw AgentTransportError.invalidConfiguration }
        self.identifier = identifier
        hash = cdHash.map { String(format: "%02x", $0) }.joined()
        executable = canonical(file)
    }

    func authenticate(socket: Int32) throws {
        var token = audit_token_t()
        let expectedSize = socklen_t(MemoryLayout<audit_token_t>.size)
        var size = expectedSize
        guard getsockopt(socket, SOL_LOCAL, LOCAL_PEERTOKEN, &token, &size) == 0,
              size == expectedSize else { throw AgentTransportError.peerRejected }
        let auditData = withUnsafeBytes(of: &token) { Data($0) }
        try authenticate(attributes: [kSecGuestAttributeAudit as String: auditData] as CFDictionary)
    }

    func matches(processIdentifier: Int32) -> Bool {
        guard processIdentifier > 0 else { return false }
        do {
            try authenticate(attributes: [kSecGuestAttributePid as String: processIdentifier] as CFDictionary)
            return true
        } catch {
            return false
        }
    }

    private func authenticate(attributes: CFDictionary) throws {
        var dynamic: SecCode?
        guard SecCodeCopyGuestWithAttributes(nil, attributes, SecCSFlags(), &dynamic) == errSecSuccess,
              let dynamic,
              SecCodeCheckValidity(dynamic, SecCSFlags(), try AgentCodeSigning.pinnedRequirement(identifier: identifier, hash: hash)) == errSecSuccess else {
            throw AgentTransportError.peerRejected
        }
        var staticPeer: SecStaticCode?
        guard SecCodeCopyStaticCode(dynamic, SecCSFlags(), &staticPeer) == errSecSuccess,
              let staticPeer,
              let file = try signingInfo(staticPeer)[kSecCodeInfoMainExecutable as String] as? URL,
              canonical(file) == executable else { throw AgentTransportError.peerRejected }
    }

    func verify(at url: URL) throws {
        let code = try staticCode(at: url)
        try requireValid(code, requirement: AgentCodeSigning.pinnedRequirement(identifier: identifier, hash: hash))
        guard let file = try signingInfo(code)[kSecCodeInfoMainExecutable as String] as? URL,
              canonical(file) == executable else { throw AgentTransportError.invalidConfiguration }
    }
}

private func executableURL() throws -> URL {
    var size: UInt32 = 0
    _ = _NSGetExecutablePath(nil, &size)
    guard size > 0 else { throw AgentTransportError.invalidConfiguration }
    var bytes = [CChar](repeating: 0, count: Int(size))
    guard _NSGetExecutablePath(&bytes, &size) == 0 else { throw AgentTransportError.invalidConfiguration }
    return bytes.withUnsafeBufferPointer {
        canonical(URL(fileURLWithFileSystemRepresentation: $0.baseAddress!, isDirectory: false, relativeTo: nil))
    }
}

private func canonical(_ file: URL) -> URL {
    file.resolvingSymlinksInPath().standardizedFileURL
}

private func staticCode(at url: URL) throws -> SecStaticCode {
    var code: SecStaticCode?
    guard SecStaticCodeCreateWithPath(url as CFURL, SecCSFlags(), &code) == errSecSuccess,
          let code else { throw AgentTransportError.invalidConfiguration }
    return code
}

func signingInfo(_ code: SecStaticCode) throws -> [String: Any] {
    var information: CFDictionary?
    let flags = SecCSFlags(rawValue: kSecCSSigningInformation)
    guard SecCodeCopySigningInformation(code, flags, &information) == errSecSuccess,
          let info = information as? [String: Any] else { throw AgentTransportError.invalidConfiguration }
    return info
}

private func requireValid(_ code: SecStaticCode, requirement: SecRequirement) throws {
    guard SecStaticCodeCheckValidity(code, AgentCodeSigning.validityFlags, requirement) == errSecSuccess else {
        throw AgentTransportError.invalidConfiguration
    }
}
