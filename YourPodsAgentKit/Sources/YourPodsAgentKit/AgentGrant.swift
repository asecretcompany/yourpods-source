import Foundation

public enum AgentGrant: String, Codable, CaseIterable, Sendable {
    case readLibrary
    case editUpNext
    case controlPlayback
}

/// The app supplies a durable incarnation, including for its on-device Vault scope.
public struct AgentProfileBinding: Codable, Hashable, Sendable {
    public let scope: String
    public let incarnation: UUID

    public init(scope: String, incarnation: UUID) {
        self.scope = scope
        self.incarnation = incarnation
    }

    var isValid: Bool {
        !scope.isEmpty && scope.utf8.count <= 256 && incarnation != AgentCredential.zeroID
    }
}

/// Passed to trusted callers at pairing or renewal. Durable state contains only its verifier.
public struct AgentCredential: Sendable {
    static let secretLength = 32
    static let zeroID = UUID(uuid: (0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0))

    public let connectionID: UUID
    let secret: Data

    public var bearerToken: String {
        secret.base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }

    public init?(connectionID: UUID, bearerToken: String) {
        guard bearerToken.utf8.count == 43,
              let secret = Data(base64Encoded: bearerToken
                .replacingOccurrences(of: "-", with: "+")
                .replacingOccurrences(of: "_", with: "/") + "="),
              let credential = Self(connectionID: connectionID, secret: secret),
              credential.bearerToken == bearerToken else { return nil }
        self = credential
    }

    init?(connectionID: UUID, secret: Data) {
        guard connectionID != Self.zeroID, secret.count == Self.secretLength else { return nil }
        self.connectionID = connectionID
        self.secret = secret
    }
}
