import Foundation
import Observation
import os
import YourPodsAgentKit

enum MacAgentConnectionError: Error {
    case unavailable
    case notAllowed
    case storageUnavailable
}

struct MacAgentIssuedConnection {
    let id: UUID
    let configurationJSON: String
}

/// Keeps credentials inside composition. Adapters receive only the operation's
/// profile, session, deadline, and a live authorization check.
@MainActor
struct MacAgentOperationContext {
    let connectionID: UUID
    let profile: AgentProfileBinding
    let profileGeneration: UInt64
    let session: AgentSessionIdentity
    let deadline: ContinuousClock.Instant
    private let checkGrant: (AgentGrant) -> Bool

    init(connectionID: UUID, profile: AgentProfileBinding, profileGeneration: UInt64,
         session: AgentSessionIdentity, deadline: ContinuousClock.Instant, checkGrant: @escaping (AgentGrant) -> Bool) {
        self.connectionID = connectionID
        self.profile = profile
        self.profileGeneration = profileGeneration
        self.session = session
        self.deadline = deadline
        self.checkGrant = checkGrant
    }

    func allows(_ grant: AgentGrant) -> Bool { checkGrant(grant) }
}

@MainActor
@Observable
final class MacAgentConnections {
    struct Profile: Equatable {
        let localKey: String
        let ownerKey: String
        let generation: UInt64
    }

    struct Authority: Equatable {
        let profile: Profile?
        let macUnlocked: Bool
        let macUnlockRevision: UInt64
    }

    struct Endpoint {
        let buildIdentity: String
        let helperURL: URL
        let isAuthorizationFixture: Bool
        let consumeBackgroundLaunch: () -> Bool
        let publish: (AgentLaunchSnapshot) throws -> Void
        let withdraw: () throws -> Void
        let listen: (@escaping @Sendable (AgentOperation, AgentCredential, ContinuousClock.Instant) async -> AgentOperationResult) throws -> (() -> Void)
    }

    private static let logger = Logger(subsystem: "com.yourpods", category: "MacAgentConnections")
    private(set) static weak var launchedConnections: MacAgentConnections?

    private var policy: AgentAccessPolicy
    private(set) var isBackgroundLaunch = false
    private(set) var configurationAuthorityRevision = UUID()
    @ObservationIgnored private var incarnations: [String: UUID]
    @ObservationIgnored private let storage: MacAgentConsentStorage
    @ObservationIgnored private let makeEndpoint: () throws -> Endpoint
    @ObservationIgnored private let readAuthority: () -> Authority
    @ObservationIgnored private let respond: (AgentOperation, MacAgentOperationContext, Bool) async -> AgentOperationResult
    @ObservationIgnored private let monitorRefunds: () -> Void
    @ObservationIgnored private var currentAuthority: Authority?
    @ObservationIgnored private var endpoint: Endpoint?
    @ObservationIgnored private var stopListener: (() -> Void)?
    @ObservationIgnored private var isOperational = false
    @ObservationIgnored private var isObserving = false
    @ObservationIgnored private var didStartRefundMonitoring = false

    var isEnabled: Bool { policy.state.isEnabled }
    var connections: [AgentConnectionSummary] { policy.state.connections }

    func isCurrentProfile(_ connection: AgentConnectionSummary) -> Bool {
        // Tie SwiftUI updates to the observable revision while the process owns
        // the actual profile and incarnation bookkeeping.
        _ = configurationAuthorityRevision
        guard let status = currentAuthority?.profile,
              let incarnation = incarnations[status.localKey] else { return false }
        return connection.profile == AgentProfileBinding(scope: status.ownerKey, incarnation: incarnation)
    }

    init(storage: MacAgentConsentStorage, makeEndpoint: @escaping () throws -> Endpoint,
         readAuthority: @escaping () -> Authority,
         respond: @escaping (AgentOperation, MacAgentOperationContext, Bool) async -> AgentOperationResult,
         monitorRefunds: @escaping () -> Void) throws {
        let document = try storage.load()
        policy = AgentAccessPolicy(state: document.policy)
        incarnations = document.incarnations
        self.storage = storage
        self.makeEndpoint = makeEndpoint
        self.readAuthority = readAuthority
        self.respond = respond
        self.monitorRefunds = monitorRefunds
    }

    static func live(isTestHost: Bool, gate: MacFeatureGate, settings: SettingsManager,
                     podcast: PodcastManager, audio: AudioManager,
                     authorizationFixture: MacAgentAuthorizationFixture?,
                     dispatch: @escaping (AgentOperation, MacAgentOperationContext) async -> AgentOperationResult = { operation, _ in
                         if case .discover = operation { return .tools([]) }
                         return .failure(.unavailable)
                     }, monitorRefunds: @escaping () -> Void) -> MacAgentConnections? {
        guard !isTestHost,
              let directory = try? MacAgentConsentStorage.supportDirectory() else { return nil }
        do {
            return try MacAgentConnections(storage: .privateFile(in: directory, initialFixtureURL: authorizationFixture?.initialConsentURL), makeEndpoint: {
                guard let configuration = try AgentTransportConfiguration.productionForApp(bundle: .main) else {
                    throw MacAgentConnectionError.unavailable
                }
                return Endpoint(buildIdentity: configuration.buildIdentity, helperURL: configuration.helperURL,
                                isAuthorizationFixture: configuration.isAuthorizationFixture,
                                consumeBackgroundLaunch: configuration.consumeBackgroundLaunch,
                                publish: configuration.launchSnapshotFile.publish,
                                withdraw: configuration.launchSnapshotFile.withdraw, listen: { handler in
                                    let listener = configuration.makeListener(handler: handler)
                                    try listener.start()
                                    return { listener.stop() }
                                })
            }, readAuthority: { [weak gate, weak settings, weak podcast] in
                let profile: Profile?
                if let settings, let podcast, let lease = podcast.captureDiscoveryLease() {
                    if let activeID = settings.activeProfileId {
                        profile = settings.activeProfile?.id == activeID
                            ? Profile(localKey: "profile:" + activeID, ownerKey: lease.ownerKey, generation: lease.generation)
                            : nil
                    } else if lease.ownerKey == "legacy-vault" {
                        profile = Profile(localKey: "legacy-vault", ownerKey: lease.ownerKey, generation: lease.generation)
                    } else {
                        profile = nil
                    }
                } else {
                    profile = nil
                }
                return Authority(profile: profile, macUnlocked: gate?.isMacUnlocked == true,
                                 macUnlockRevision: gate?.macUnlockRevision ?? 0)
            }, respond: { [weak audio] operation, context, isAuthorizationFixture in
                if isAuthorizationFixture, let authorizationFixture, let audio {
                    return await authorizationFixture.respond(to: operation, audio: audio)
                }
                return await dispatch(operation, context)
            }, monitorRefunds: monitorRefunds)
        } catch {
            logger.error("Local Agent Access consent is unavailable")
            return nil
        }
    }

    func start() {
        guard !isObserving else { return }
        Self.launchedConnections = self
        if policy.state.isEnabled {
            do {
                let endpoint = try resolveEndpoint()
                isBackgroundLaunch = endpoint.consumeBackgroundLaunch()
                startRefundMonitoring()
            } catch {
                Self.logger.error("Local Agent Access transport is unavailable: \(String(describing: error), privacy: .public)")
            }
        }
        isObserving = true
        observeAuthority()
    }

    func stop() {
        isObserving = false
        isOperational = false
        stopListener?()
        stopListener = nil
        // Preserve the effective publication so an eligible helper may cold-launch again.
    }

    func completeBackgroundLaunch() {
        if isBackgroundLaunch { isBackgroundLaunch = false }
    }

    func setEnabled(_ enabled: Bool) throws {
        refreshAuthority()
        var candidate = policy
        guard candidate.setEnabled(enabled) else { throw MacAgentConnectionError.notAllowed }
        try commit(candidate, incarnations: incarnations)
        if enabled { startRefundMonitoring() }
    }

    func createConnection(label: String) throws -> MacAgentIssuedConnection {
        refreshAuthority()
        var candidate = policy
        guard let credential = try candidate.pair(label: label) else { throw MacAgentConnectionError.notAllowed }
        return try issue(credential, candidate: candidate)
    }

    func renewConnection(id: UUID) throws -> MacAgentIssuedConnection {
        refreshAuthority()
        var candidate = policy
        guard let credential = try candidate.renew(connectionID: id) else { throw MacAgentConnectionError.notAllowed }
        return try issue(credential, candidate: candidate)
    }

    func revokeConnection(id: UUID) throws {
        refreshAuthority()
        var candidate = policy
        guard candidate.revoke(connectionID: id) else { throw MacAgentConnectionError.notAllowed }
        try commit(candidate, incarnations: incarnations)
    }

    func setGrant(_ grant: AgentGrant, enabled: Bool, connectionID: UUID) throws {
        refreshAuthority()
        var candidate = policy
        guard candidate.setGrant(grant, enabled: enabled, connectionID: connectionID) else {
            throw MacAgentConnectionError.notAllowed
        }
        try commit(candidate, incarnations: incarnations)
    }

    func retireProfile(id: String) {
        var remaining = incarnations
        guard let retired = remaining.removeValue(forKey: "profile:" + id) else { return }
        var candidate = policy
        for row in candidate.state.connections where row.profile.incarnation == retired {
            candidate.revoke(connectionID: row.id)
        }
        do { try commit(candidate, incarnations: remaining) }
        catch {
            // Even if the disk is temporarily unavailable, this process must never
            // release data for the retired incarnation.
            incarnations = remaining
            policy = candidate
            currentAuthority = nil
            failClosed()
        }
    }

    private func startRefundMonitoring() {
        guard !didStartRefundMonitoring else { return }
        didStartRefundMonitoring = true
        monitorRefunds()
    }

    private func observeAuthority() {
        withObservationTracking {
            refreshAuthority()
        } onChange: { [weak self] in
            Task { @MainActor [weak self] in
                guard let self, self.isObserving else { return }
                self.observeAuthority()
            }
        }
    }

    func refreshAuthority() {
        let latest = readAuthority()
        guard latest != currentAuthority else { return }
        currentAuthority = latest
        configurationAuthorityRevision = UUID()
        let binding = latest.profile.map { profile in
            let incarnation = incarnations[profile.localKey] ?? UUID()
            incarnations[profile.localKey] = incarnation
            return AgentProfileBinding(scope: profile.ownerKey, incarnation: incarnation)
        }
        policy.updateAuthority(profile: binding, macUnlocked: latest.macUnlocked,
                               profileGeneration: latest.profile?.generation, macUnlockRevision: latest.macUnlockRevision)
        guard isObserving, policy.state.isEnabled else { return }
        do { try publishAndListen() }
        catch {
            Self.logger.error("⟦agent⟧ publish failed: \(String(describing: error), privacy: .public)")
            failClosed()
        }
    }

    private func issue(_ credential: AgentCredential, candidate: AgentAccessPolicy) throws -> MacAgentIssuedConnection {
        let endpoint = try resolveEndpoint()
        // Keep the credential ephemeral. Only the caller receives a formatted copy.
        let snippet: [String: Any] = [
            "command": endpoint.helperURL.path,
            "args": [String](),
            "env": ["YOURPODS_MCP_CONNECTION": credential.connectionID.uuidString,
                    "YOURPODS_MCP_TOKEN": credential.bearerToken],
        ]
        let data = try JSONSerialization.data(withJSONObject: snippet, options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes])
        try commit(candidate, incarnations: incarnations, rollbackOnPublicationFailure: true)
        return .init(id: credential.connectionID, configurationJSON: String(decoding: data, as: UTF8.self))
    }

    private func commit(_ candidate: AgentAccessPolicy, incarnations next: [String: UUID],
                        rollbackOnPublicationFailure: Bool = false) throws {
        if policy.state.isEnabled || candidate.state.isEnabled || endpoint != nil {
            let endpoint = try resolveEndpoint()
            isOperational = false
            do { try endpoint.withdraw() }
            catch {
                Self.logger.error("⟦agent⟧ withdraw failed: \(String(describing: error), privacy: .public)")
                failClosed(); throw MacAgentConnectionError.storageUnavailable
            }
        }
        let old = MacAgentConsentDocument(policy: policy.state, incarnations: incarnations)
        do {
            try storage.save(MacAgentConsentDocument(policy: candidate.state, incarnations: next))
        } catch {
            Self.logger.error("⟦agent⟧ consent save failed: \(String(describing: error), privacy: .public)")
            failClosed()
            throw MacAgentConnectionError.storageUnavailable
        }
        policy = candidate
        incarnations = next
        do {
            try publishAndListen()
        } catch {
            Self.logger.error("⟦agent⟧ publish failed: \(String(describing: error), privacy: .public)")
            failClosed()
            if rollbackOnPublicationFailure {
                // If delivery failed, revoke the undelivered credential. If rollback
                // cannot be saved, keep wake permission withdrawn and require renewal.
                if (try? storage.save(old)) != nil {
                    self.incarnations = old.incarnations
                    policy = AgentAccessPolicy(state: old.policy)
                    currentAuthority = nil
                }
            }
            throw MacAgentConnectionError.storageUnavailable
        }
    }

    private func resolveEndpoint() throws -> Endpoint {
        if let endpoint { return endpoint }
        let endpoint = try makeEndpoint()
        self.endpoint = endpoint
        return endpoint
    }

    private func publishAndListen() throws {
        guard policy.state.isEnabled else {
            isOperational = false
            stopListener?()
            stopListener = nil
            return
        }
        let endpoint = try resolveEndpoint()
        guard currentAuthority?.macUnlocked == true, currentAuthority?.profile != nil else {
            isOperational = false
            stopListener?()
            stopListener = nil
            try endpoint.withdraw()
            return
        }
        if stopListener == nil {
            stopListener = try endpoint.listen { [weak self] operation, credential, deadline in
                guard let self else { return .failure(.unavailable) }
                return await self.handle(operation, credential: credential, deadline: deadline)
            }
        }
        try endpoint.publish(policy.launchSnapshot(build: endpoint.buildIdentity))
        isOperational = true
    }

    private func failClosed() {
        isOperational = false
        stopListener?()
        stopListener = nil
        do { try endpoint?.withdraw() }
        catch { Self.logger.error("Could not withdraw Local Agent Access wake permission") }
    }

    private func handle(_ operation: AgentOperation, credential: AgentCredential,
                        deadline: ContinuousClock.Instant) async -> AgentOperationResult {
        refreshAuthority()
        guard isOperational, !Task.isCancelled,
              let profile = currentAuthority?.profile, let incarnation = incarnations[profile.localKey],
              let epoch = policy.authorize(credential, requiring: .readLibrary, deadline: deadline)
        else { return .failure(.unavailable) }
        let context = MacAgentOperationContext(connectionID: credential.connectionID,
            profile: .init(scope: profile.ownerKey, incarnation: incarnation), profileGeneration: profile.generation,
            session: epoch.session, deadline: deadline, checkGrant: { [weak self] grant in
                guard let self else { return false }
                self.refreshAuthority()
                guard isOperational, !Task.isCancelled, policy.isCurrent(epoch) else { return false }
                return grant == .readLibrary || policy.authorize(credential, requiring: grant, deadline: deadline) != nil
            })
        let result = await respond(operation, context, endpoint?.isAuthorizationFixture == true)
        return context.allows(.readLibrary) ? result : .failure(.unavailable)
    }
}
