import CryptoKit
import Foundation
import Security

public struct AgentConnectionSummary: Identifiable, Sendable, Equatable {
    public let id: UUID
    public let label: String
    public let profile: AgentProfileBinding
    public let grants: Set<AgentGrant>
}

fileprivate struct AgentConnectionRecord: Codable, Sendable {
    let id: UUID
    let label: String
    let profile: AgentProfileBinding
    var optionalGrants: Set<AgentGrant>
    var verifier: Data
    var revision: UUID

    var grants: Set<AgentGrant> { optionalGrants.union([.readLibrary]) }
    var summary: AgentConnectionSummary {
        .init(id: id, label: label, profile: profile, grants: grants)
    }
    var isValid: Bool {
        id != AgentCredential.zeroID && revision != AgentCredential.zeroID && profile.isValid
            && label == Self.normalizedLabel(label) && !optionalGrants.contains(.readLibrary)
            && verifier.count == AgentVerifier.length
    }

    static func normalizedLabel(_ label: String) -> String? {
        let trimmed = label.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed.utf8.count <= 128,
              !trimmed.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains)
        else { return nil }
        return trimmed
    }
}

/// App-owned consent. The helper only reads the narrower effective launch snapshot.
public struct AgentAccessState: Codable, Sendable {
    private static let schema = 1
    private let version: Int
    public fileprivate(set) var isEnabled: Bool
    fileprivate var records: [AgentConnectionRecord]

    public init() {
        version = Self.schema
        isEnabled = false
        records = []
    }

    public var connections: [AgentConnectionSummary] { records.map(\.summary) }

    private enum CodingKeys: String, CodingKey { case version, isEnabled, records }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        version = try container.decode(Int.self, forKey: .version)
        guard version == Self.schema else {
            throw DecodingError.dataCorruptedError(forKey: .version, in: container, debugDescription: "Unknown agent consent version")
        }
        isEnabled = try container.decode(Bool.self, forKey: .isEnabled)
        records = try container.decode([AgentConnectionRecord].self, forKey: .records)
        guard records.allSatisfy(\.isValid), Set(records.map(\.id)).count == records.count else {
            throw DecodingError.dataCorruptedError(forKey: .records, in: container, debugDescription: "Invalid agent connection records")
        }
    }
}

/// Helper-readable wake permission. Names, profile metadata, and tool grants stay with the app.
public struct AgentLaunchSnapshot: Codable, Sendable {
    fileprivate struct Entry: Codable, Sendable {
        let id: UUID
        let verifier: Data
    }

    private static let schema = 1
    private let version: Int
    private let build: String
    private let entries: [Entry]

    fileprivate init(build: String, entries: [Entry]) {
        version = Self.schema
        self.build = build
        self.entries = entries
    }

    private enum CodingKeys: String, CodingKey { case version, build, entries }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        version = try container.decode(Int.self, forKey: .version)
        guard version == Self.schema else {
            throw DecodingError.dataCorruptedError(forKey: .version, in: container, debugDescription: "Unknown agent launch state version")
        }
        build = try container.decode(String.self, forKey: .build)
        guard Self.validBuild(build) else {
            throw DecodingError.dataCorruptedError(forKey: .build, in: container, debugDescription: "Invalid agent launch build")
        }
        entries = try container.decode([Entry].self, forKey: .entries)
        guard entries.allSatisfy({ $0.id != AgentCredential.zeroID && $0.verifier.count == AgentVerifier.length }),
              Set(entries.map(\.id)).count == entries.count else {
            throw DecodingError.dataCorruptedError(forKey: .entries, in: container, debugDescription: "Invalid agent launch records")
        }
    }

    public func permits(_ credential: AgentCredential?, currentBuild: String) -> Bool {
        guard Self.validBuild(build), build == currentBuild, let credential,
              let entry = entries.first(where: { $0.id == credential.connectionID })
        else { return false }
        return AgentVerifier.matches(credential, verifier: entry.verifier)
    }

    private static func validBuild(_ build: String) -> Bool {
        !build.isEmpty && build.utf8.count <= 128
    }
}

/// Process-local proof of an admitted request. The app rechecks it just before a
/// side effect or releasing results, using the request's own execution deadline.
public struct AgentSessionIdentity: Hashable, Sendable {
    fileprivate let generation: UUID
    fileprivate let connectionID: UUID
    fileprivate let revision: UUID
}

public struct AgentRequestEpoch: Sendable {
    public var session: AgentSessionIdentity {
        .init(generation: generation, connectionID: connectionID, revision: revision)
    }

    fileprivate let generation: UUID
    fileprivate let connectionID: UUID
    fileprivate let revision: UUID
    fileprivate let grant: AgentGrant
    fileprivate let deadline: ContinuousClock.Instant
}

public enum AgentCredentialError: Error {
    case randomnessUnavailable
    case secretDidNotRotate
}

public struct AgentAccessPolicy: Sendable {
    public private(set) var state: AgentAccessState
    private var activeProfile: AgentProfileBinding?
    private var profileGeneration: UInt64?
    private var macUnlockRevision: UInt64?
    private var macUnlocked = false
    private var generation = UUID()
    private let randomBytes: @Sendable () throws -> Data

    public init(state: AgentAccessState = .init(), randomBytes: (@Sendable () throws -> Data)? = nil) {
        self.state = state
        self.randomBytes = randomBytes ?? Self.systemRandomBytes
    }

    public mutating func updateAuthority(profile: AgentProfileBinding?, macUnlocked: Bool,
                                         profileGeneration: UInt64? = nil, macUnlockRevision: UInt64? = nil) {
        let profile = profile.flatMap { $0.isValid ? $0 : nil }
        guard activeProfile != profile || self.macUnlocked != macUnlocked
                || self.profileGeneration != profileGeneration
                || self.macUnlockRevision != macUnlockRevision else { return }
        activeProfile = profile
        self.profileGeneration = profileGeneration
        self.macUnlockRevision = macUnlockRevision
        self.macUnlocked = macUnlocked
        generation = UUID()
    }

    @discardableResult
    public mutating func setEnabled(_ enabled: Bool) -> Bool {
        guard !enabled || (macUnlocked && activeProfile != nil) else { return false }
        if state.isEnabled != enabled {
            state.isEnabled = enabled
            generation = UUID()
        }
        return true
    }

    public mutating func pair(label: String) throws -> AgentCredential? {
        guard let profile = eligibleProfile, let label = AgentConnectionRecord.normalizedLabel(label) else { return nil }
        let id = UUID()
        let credential = try newCredential(connectionID: id)
        state.records.append(.init(id: id, label: label, profile: profile, optionalGrants: [],
                                   verifier: AgentVerifier.make(credential), revision: UUID()))
        return credential
    }

    @discardableResult
    public mutating func setGrant(_ grant: AgentGrant, enabled: Bool, connectionID: UUID) -> Bool {
        guard grant != .readLibrary, let profile = eligibleProfile,
              let index = state.records.firstIndex(where: { $0.id == connectionID && $0.profile == profile })
        else { return false }
        if state.records[index].optionalGrants.contains(grant) != enabled {
            if enabled { state.records[index].optionalGrants.insert(grant) }
            else { state.records[index].optionalGrants.remove(grant) }
            state.records[index].revision = UUID()
        }
        return true
    }

    @discardableResult
    public mutating func revoke(connectionID: UUID) -> Bool {
        guard let index = state.records.firstIndex(where: { $0.id == connectionID }) else { return false }
        state.records.remove(at: index)
        return true
    }

    /// Remove consent for a profile incarnation as part of its deletion, even when another profile is active.
    public mutating func revokeAll(for profile: AgentProfileBinding) {
        state.records.removeAll { $0.profile == profile }
    }

    public mutating func renew(connectionID: UUID) throws -> AgentCredential? {
        guard let profile = eligibleProfile,
              let index = state.records.firstIndex(where: { $0.id == connectionID && $0.profile == profile })
        else { return nil }
        let credential = try newCredential(connectionID: connectionID)
        guard !AgentVerifier.matches(credential, verifier: state.records[index].verifier) else {
            throw AgentCredentialError.secretDidNotRotate
        }
        state.records[index].verifier = AgentVerifier.make(credential)
        state.records[index].revision = UUID()
        return credential
    }

    public func authorize(_ credential: AgentCredential?, requiring grant: AgentGrant,
                          deadline: ContinuousClock.Instant, now: ContinuousClock.Instant = .now) -> AgentRequestEpoch? {
        guard now < deadline, let credential, let profile = eligibleProfile,
              let record = state.records.first(where: { $0.id == credential.connectionID && $0.profile == profile }),
              record.grants.contains(grant), AgentVerifier.matches(credential, verifier: record.verifier)
        else { return nil }
        return .init(generation: generation, connectionID: record.id, revision: record.revision,
                     grant: grant, deadline: deadline)
    }

    public func isCurrent(_ epoch: AgentRequestEpoch, now: ContinuousClock.Instant = .now) -> Bool {
        guard now < epoch.deadline, epoch.generation == generation, let profile = eligibleProfile,
              let record = state.records.first(where: { $0.id == epoch.connectionID && $0.profile == profile })
        else { return false }
        return record.revision == epoch.revision && record.grants.contains(epoch.grant)
    }

    public func launchSnapshot(build: String) -> AgentLaunchSnapshot {
        guard let profile = eligibleProfile else { return .init(build: build, entries: []) }
        let entries = state.records.compactMap { record -> AgentLaunchSnapshot.Entry? in
            guard record.profile == profile else { return nil }
            return .init(id: record.id, verifier: record.verifier)
        }
        return .init(build: build, entries: entries)
    }

    private var eligibleProfile: AgentProfileBinding? { state.isEnabled && macUnlocked ? activeProfile : nil }

    private func newCredential(connectionID: UUID) throws -> AgentCredential {
        guard let credential = AgentCredential(connectionID: connectionID, secret: try randomBytes()) else {
            throw AgentCredentialError.randomnessUnavailable
        }
        return credential
    }

    private static func systemRandomBytes() throws -> Data {
        var bytes = [UInt8](repeating: 0, count: AgentCredential.secretLength)
        let status = bytes.withUnsafeMutableBufferPointer { buffer in
            guard let base = buffer.baseAddress else { return errSecParam }
            return SecRandomCopyBytes(kSecRandomDefault, buffer.count, base)
        }
        guard status == errSecSuccess else { throw AgentCredentialError.randomnessUnavailable }
        return Data(bytes)
    }
}

private enum AgentVerifier {
    static let length = SHA256.byteCount

    static func make(_ credential: AgentCredential) -> Data {
        Data(HMAC<SHA256>.authenticationCode(for: message(credential.connectionID),
                                             using: SymmetricKey(data: credential.secret)))
    }

    static func matches(_ credential: AgentCredential, verifier: Data) -> Bool {
        verifier.count == length && HMAC<SHA256>.isValidAuthenticationCode(
            verifier, authenticating: message(credential.connectionID), using: SymmetricKey(data: credential.secret)
        )
    }

    private static func message(_ connectionID: UUID) -> Data {
        Data("com.yourpods.agent-access/connection-verifier/v1/\(connectionID.uuidString)".utf8)
    }
}
