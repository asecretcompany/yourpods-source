import Foundation
import MCP
import YourPodsAgentKit

@main
struct YourPodsMCP {
    static func main() async throws {
        let paired = makePairedClient()
        let fixture = try? AgentTransportConfiguration.fixtureForEmbeddedHelper()
        let fixtureClient = fixture.map { AgentFixtureClient(configuration: $0) }
        let server = Server(
            name: "YourPods",
            version: "0.1.0",
            capabilities: .init(tools: .init())
        )

        await server.withMethodHandler(ListTools.self) { _ in
            if let paired, case .tools(let descriptors) = await paired.perform(.discover) {
                return .init(tools: try descriptors.map(makeTool))
            }
            if fixtureClient != nil {
                return .init(tools: [try makeTool(fixtureDescriptor)])
            }
            return .init(tools: [])
        }

        await server.withMethodHandler(CallTool.self) { params in
            if let paired {
                let supplied = params.arguments ?? [:]
                guard let json = try? JSONEncoder().encode(supplied),
                      json.count <= 15_360,
                      let arguments = try? JSONDecoder().decode([String: AgentJSONValue].self, from: json) else {
                    return failure(.invalidArguments)
                }
                switch await paired.perform(.call(name: params.name, arguments: arguments)) {
                case .success(let result): return try success(result)
                case .failure(let error): return failure(error)
                case .tools: return failure(.unavailable)
                }
            }
            guard let fixtureClient, params.name == fixtureDescriptor.name, params.arguments?.isEmpty ?? true else {
                return failure(.unavailable)
            }
            do {
                let state = try await fixtureClient.getNowPlaying()
                let episode = state.episode.map { AgentJSONValue.string($0) } ?? .null
                return try success(.object(["episode": episode]))
            } catch {
                return failure(.unavailable)
            }
        }

        try await server.start(transport: StdioTransport())
        await server.waitUntilCompleted()
        await server.stop()
    }

    private static func makePairedClient() -> AgentPairedClient? {
        let environment = ProcessInfo.processInfo.environment
        guard let id = environment["YOURPODS_MCP_CONNECTION"], id.utf8.count == 36,
              let connectionID = UUID(uuidString: id),
              let token = environment["YOURPODS_MCP_TOKEN"],
              let credential = AgentCredential(connectionID: connectionID, bearerToken: token),
              let configuration = try? AgentTransportConfiguration.productionForEmbeddedHelper() else { return nil }
        return AgentPairedClient(configuration: configuration, credential: credential)
    }

    private static func makeTool(_ descriptor: AgentToolDescriptor) throws -> Tool {
        Tool(
            name: descriptor.name,
            description: descriptor.description,
            inputSchema: try Value(descriptor.inputSchema),
            annotations: .init(
                readOnlyHint: descriptor.readOnly,
                destructiveHint: descriptor.destructive,
                idempotentHint: descriptor.idempotent,
                openWorldHint: false
            )
        )
    }

    private static func success(_ payload: AgentJSONValue) throws -> CallTool.Result {
        let json = try JSONEncoder().encode(payload)
        return try .init(
            content: [.text(text: String(decoding: json, as: UTF8.self), annotations: nil, _meta: nil)],
            structuredContent: payload,
            isError: false
        )
    }

    private static func failure(_ error: AgentToolError) -> CallTool.Result {
        let message: String
        switch error {
        case .invalidArguments: message = "The YourPods tool arguments are invalid."
        case .indeterminate: message = "YourPods lost the acknowledgement. Check the current state before trying again."
        default: message = "That YourPods tool is unavailable."
        }
        let status: Value? = .object(["error": .string(error.rawValue)])
        return .init(
            content: [.text(text: message, annotations: nil, _meta: nil)],
            structuredContent: status,
            isError: true
        )
    }

    private static let fixtureDescriptor = AgentToolDescriptor(
        name: "get_now_playing",
        description: "Read the isolated fixture’s Now Playing state.",
        inputSchema: .object([
            "type": .string("object"),
            "properties": .object([:]),
            "additionalProperties": .bool(false)
        ]),
        readOnly: true,
        destructive: false,
        idempotent: true
    )
}
