import Foundation

public enum AgentOperation: Codable, Equatable, Sendable {
    case discover
    case call(name: String, arguments: [String: AgentJSONValue])

    var isCall: Bool {
        if case .call = self { return true }
        return false
    }

    var hasValidToolName: Bool {
        guard case .call(let name, _) = self else { return true }
        return (1...128).contains(name.utf8.count) && name.utf8.allSatisfy {
            (48...57).contains($0) || (65...90).contains($0) || (97...122).contains($0)
                || $0 == 45 || $0 == 46 || $0 == 95
        }
    }
}

public enum AgentOperationResult: Codable, Equatable, Sendable {
    case tools([AgentToolDescriptor])
    case success(AgentJSONValue)
    case failure(AgentToolError)
}

/// Created one peer-authenticated exchange at a time. No persisted or logged secret.
struct AgentWireOperation: Codable, Sendable {
    let operation: AgentOperation
    private let connectionID: UUID
    private let token: String

    init(_ operation: AgentOperation, credential: AgentCredential) {
        self.operation = operation
        connectionID = credential.connectionID
        token = credential.bearerToken
    }

    var credential: AgentCredential? {
        AgentCredential(connectionID: connectionID, bearerToken: token)
    }
}
