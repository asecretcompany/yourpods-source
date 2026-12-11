import Foundation

public enum AgentReference: Hashable, Sendable {
    case podcast(String)
    case episode(feed: String, guid: String)
    case queueRow(feed: String, guid: String, audio: String)
    case cursor(collection: String, after: String, revision: Int)
}

/// A single authorization session owns this in-memory namespace.
public struct AgentReferences {
    private var handles: [AgentReference: String] = [:]
    private var targets: [String: AgentReference] = [:]

    public init() {}
    public mutating func handle(for target: AgentReference) -> String {
        if let handle = handles[target] { return handle }
        let handle = UUID().uuidString
        targets[handle] = target
        handles[target] = handle
        return handle
    }
    public func resolve(_ handle: String) throws -> AgentReference {
        guard let target = targets[handle] else { throw AgentToolError.unavailable }
        return target
    }
}
