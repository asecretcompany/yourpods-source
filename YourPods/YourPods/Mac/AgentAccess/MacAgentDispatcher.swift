import YourPodsAgentKit

/// One catalog selects the descriptor, required grant, and validated typed call.
/// The adapters reuse app behavior and check the context at their final effect boundary.
@MainActor
struct MacAgentDispatcher {
    typealias Route = (AgentToolCall, MacAgentOperationContext) async throws -> AgentJSONValue

    private let read: Route
    private let mutate: Route?

    init(read: @escaping Route, mutate: Route? = nil) {
        self.read = read
        self.mutate = mutate
    }

    func dispatch(_ operation: AgentOperation, context: MacAgentOperationContext) async -> AgentOperationResult {
        guard context.allows(.readLibrary) else { return .failure(.unavailable) }
        do {
            switch operation {
            case .discover:
                let grants = Set(AgentGrant.allCases.filter { grant in
                    (grant == .readLibrary || mutate != nil) && context.allows(grant)
                })
                return .tools(AgentToolCatalog.descriptors(grants: grants))
            case let .call(name, arguments):
                let grant = try AgentToolCatalog.requiredGrant(for: name)
                guard context.allows(grant), let route = grant == .readLibrary ? read : mutate else {
                    return .failure(.unavailable)
                }
                let call = try AgentToolCatalog.decode(name: name, arguments: arguments)
                let value = try await route(call, context)
                return context.allows(grant) ? .success(value) : .failure(.unavailable)
            }
        } catch let error as AgentToolError {
            return context.allows(.readLibrary) ? .failure(error) : .failure(.unavailable)
        } catch {
            return .failure(.unavailable)
        }
    }
}
