import Foundation

/// JSON shared by the app and helper. Only the executable links the MCP SDK.
public enum AgentJSONValue: Codable, Equatable, Sendable {
    case null
    case bool(Bool)
    case int(Int)
    case double(Double)
    case string(String)
    case array([Self])
    case object([String: Self])

    public init(from decoder: any Decoder) throws {
        let container = try decoder.singleValueContainer()
        guard decoder.codingPath.count <= 32 else {
            throw DecodingError.dataCorruptedError(in: container, debugDescription: "JSON nesting limit exceeded")
        }
        if container.decodeNil() { self = .null }
        else if let value = try? container.decode(Bool.self) { self = .bool(value) }
        else if let value = try? container.decode(Int.self) { self = .int(value) }
        else if let value = try? container.decode(Double.self), value.isFinite { self = .double(value) }
        else if let value = try? container.decode(String.self) { self = .string(value) }
        else if let value = try? container.decode([Self].self) { self = .array(value) }
        else { self = try .object(container.decode([String: Self].self)) }
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.singleValueContainer()
        switch self {
        case .null: try container.encodeNil()
        case .bool(let value): try container.encode(value)
        case .int(let value): try container.encode(value)
        case .double(let value): try container.encode(value)
        case .string(let value): try container.encode(value)
        case .array(let value): try container.encode(value)
        case .object(let value): try container.encode(value)
        }
    }
}

public struct AgentToolDescriptor: Codable, Equatable, Sendable {
    public let name: String
    public let description: String
    public let inputSchema: AgentJSONValue
    public let readOnly: Bool
    public let destructive: Bool
    public let idempotent: Bool

    public init(name: String, description: String, inputSchema: AgentJSONValue,
                readOnly: Bool, destructive: Bool, idempotent: Bool) {
        self.name = name
        self.description = description
        self.inputSchema = inputSchema
        self.readOnly = readOnly
        self.destructive = destructive
        self.idempotent = idempotent
    }
}

public enum AgentToolError: String, Codable, Error, Equatable, Sendable {
    case unavailable
    case invalidArguments = "invalid_arguments"
    case indeterminate
    case notReady = "not_ready"
    case needsUserAction = "needs_user_action"
}
