import Foundation

public struct AgentPage: Equatable, Sendable {
    public let limit: Int
    public let cursor: String?
}

public enum AgentQueuePlacement: String, CaseIterable, Sendable { case end, next }
public enum AgentControlAction: String, CaseIterable, Sendable {
    case pause, stop, restart
    case skipForward = "skip_forward", skipBackward = "skip_backward", nextEpisode = "next_episode"
    case nextChapter = "next_chapter", previousChapter = "previous_chapter"
}
public enum AgentSleepTimer: Equatable, Sendable { case minutes(Int), endOfEpisode }

public enum AgentToolCall: Equatable, Sendable {
    case listPodcasts(AgentPage)
    case listEpisodes(podcast: String, page: AgentPage)
    case getEpisode(String)
    case searchEpisodes(query: String, descriptions: Bool, limit: Int)
    case getNowPlaying, getNextEpisode
    case getQueue(AgentPage)
    case queueAdd(episode: String, placement: AgentQueuePlacement)
    case queueMove(row: String, before: String?)
    case queueRemove(String)
    case playQueue, playEpisode(String), playLatest(String)
    case playbackControl(AgentControlAction), setPlaybackSpeed(Double)
    case setSleepTimer(AgentSleepTimer), extendSleepTimer(Int), cancelSleepTimer
}

private enum Field {
    case text(minimum: Int = 1, maximum: Int = 128)
    case flag
    case integer(ClosedRange<Int>)
    case number(ClosedRange<Double>)
    case choice([String])

    var schema: AgentJSONValue {
        switch self {
        case let .text(minimum, maximum):
            .object(["type": .string("string"), "minLength": .int(minimum), "maxLength": .int(maximum)])
        case .flag:
            .object(["type": .string("boolean")])
        case .integer(let bounds):
            .object(["type": .string("integer"), "minimum": .int(bounds.lowerBound), "maximum": .int(bounds.upperBound)])
        case .number(let bounds):
            .object(["type": .string("number"), "minimum": .double(bounds.lowerBound), "maximum": .double(bounds.upperBound)])
        case .choice(let values):
            .object(["type": .string("string"), "enum": .array(values.map { .string($0) })])
        }
    }

    func accepts(_ value: AgentJSONValue) -> Bool {
        switch (self, value) {
        case let (.text(minimum, maximum), .string(text)): (minimum...maximum).contains(text.count)
        case (.flag, .bool): true
        case let (.integer(range), .int(number)): range.contains(number)
        case let (.number(range), .int(number)): range.contains(Double(number))
        case let (.number(range), .double(number)): number.isFinite && range.contains(number)
        case let (.choice(options), .string(text)): options.contains(text)
        default: false
        }
    }
}

private struct Definition {
    let name: String
    let grant: AgentGrant
    let descriptor: AgentToolDescriptor
    let fields: [String: Field]
    let required: Set<String>

    init(_ name: String, _ grant: AgentGrant, _ description: String, fields: [String: Field] = [:],
         required: [String] = [], destructive: Bool = false, idempotent: Bool = false) {
        self.name = name
        self.grant = grant
        self.fields = fields
        self.required = Set(required)
        let schema = AgentJSONValue.object([
            "type": .string("object"), "properties": .object(fields.mapValues(\.schema)),
            "required": .array(required.map { .string($0) }), "additionalProperties": .bool(false)
        ])
        descriptor = .init(name: name, description: description, inputSchema: schema, readOnly: grant == .readLibrary,
                           destructive: destructive, idempotent: grant == .readLibrary || idempotent)
    }

    func validate(_ input: [String: AgentJSONValue]) throws {
        guard required.isSubset(of: input.keys),
              input.allSatisfy({ fields[$0.key]?.accepts($0.value) == true }) else { throw AgentToolError.invalidArguments }
    }
}

private struct Arguments {
    let values: [String: AgentJSONValue]
    func string(_ key: String) throws -> String {
        guard case .string(let result) = values[key] else { throw AgentToolError.invalidArguments }
        return result
    }
    func optionalString(_ key: String) -> String? {
        guard case .string(let result) = values[key] else { return nil }
        return result
    }
    func int(_ key: String) throws -> Int {
        guard case .int(let number) = values[key] else { throw AgentToolError.invalidArguments }
        return number
    }
    var limit: Int {
        guard case .int(let count) = values["limit"] else { return 20 }
        return count
    }
    var page: AgentPage { .init(limit: limit, cursor: optionalString("cursor")) }
}

/// The SDK and the app use the same wire names, grant requirements and argument schemas.
public enum AgentToolCatalog {
    private static let definitions: [Definition] = {
        let handle = Field.text()
        let paging: [String: Field] = ["limit": .integer(1...50), "cursor": handle]
        let episode: [String: Field] = ["episode_id": handle]
        let row: [String: Field] = ["queue_item_id": handle]
        let minutes = Field.integer(1...480)
        return [
            .init("list_podcasts", .readLibrary, "List public shows followed in the active library.", fields: paging),
            .init("list_episodes", .readLibrary, "Browse the visible episodes of a followed show.", fields: paging.merging(["podcast_id": handle]) { _, show in show }, required: ["podcast_id"]),
            .init("get_episode", .readLibrary, "Read one public episode from this library.", fields: episode, required: ["episode_id"]),
            .init("search_episodes", .readLibrary, "Search followed shows by episode title. Set include_descriptions to also match descriptions.", fields: ["query": .text(minimum: 3, maximum: 512), "include_descriptions": .flag, "limit": .integer(1...50)], required: ["query"]),
            .init("get_now_playing", .readLibrary, "Read the current public episode and whether it is playing."),
            .init("get_queue", .readLibrary, "Read public upcoming episodes and clips in Up Next order.", fields: paging),
            .init("get_next_episode", .readLibrary, "Read the item the player would play next."),
            .init("queue_add", .editUpNext, "Put an episode at the end of Up Next or play it next. Keeps the current episode playing.", fields: ["episode_id": handle, "placement": .choice(["end","next"])], required: ["episode_id","placement"]),
            .init("queue_move", .editUpNext, "Move an upcoming episode before another row, or to the end when the destination is omitted.", fields: ["queue_item_id": handle, "before_queue_item_id": handle], required: ["queue_item_id"]),
            .init("queue_remove", .editUpNext, "Remove one upcoming episode. The listener’s preference may mark it played or require them to choose in YourPods.", fields: row, required: ["queue_item_id"], destructive: true),
            .init("play_queue", .controlPlayback, "Start playback of Up Next."),
            .init("play_episode", .controlPlayback, "Play one public episode.", fields: episode, required: ["episode_id"]),
            .init("play_latest", .controlPlayback, "Play a followed show's latest playable episode.", fields: ["podcast_id": handle], required: ["podcast_id"]),
            .init("playback_control", .controlPlayback, "Operate the current player. Skip uses the listener’s configured intervals. Stop clears the current episode.", fields: ["action": .choice(AgentControlAction.allCases.map(\.rawValue))], required: ["action"]),
            .init("set_playback_speed", .controlPlayback, "Set the current playback rate.", fields: ["rate": .number(0.5...3)], required: ["rate"], idempotent: true),
            .init("set_sleep_timer", .controlPlayback, "Set a timer for 1–480 minutes or the end of the episode. Include minutes only in minutes mode.", fields: ["mode": .choice(["minutes","end_of_episode"]), "minutes": minutes], required: ["mode"]),
            .init("extend_sleep_timer", .controlPlayback, "Extend the active sleep timer by 1–480 minutes.", fields: ["minutes": minutes], required: ["minutes"]),
            .init("cancel_sleep_timer", .controlPlayback, "Cancel the active sleep timer.", idempotent: true)
        ]
    }()

    public static func descriptors(grants: Set<AgentGrant>) -> [AgentToolDescriptor] {
        guard grants.contains(.readLibrary) else { return [] }
        return definitions.filter { grants.contains($0.grant) }.map(\.descriptor)
    }

    private static func definition(_ name: String) throws -> Definition {
        guard let result = definitions.first(where: { $0.name == name }) else { throw AgentToolError.invalidArguments }
        return result
    }

    public static func requiredGrant(for name: String) throws -> AgentGrant { try definition(name).grant }

    public static func decode(name: String, arguments: [String: AgentJSONValue]) throws -> AgentToolCall {
        try definition(name).validate(arguments)
        let args = Arguments(values: arguments)
        switch name {
        case "list_podcasts": return .listPodcasts(args.page)
        case "list_episodes": return try .listEpisodes(podcast: args.string("podcast_id"), page: args.page)
        case "get_episode": return try .getEpisode(args.string("episode_id"))
        case "search_episodes":
            let query = try args.string("query").trimmingCharacters(in: .whitespacesAndNewlines)
            guard query.count >= 3 else { throw AgentToolError.invalidArguments }
            return .searchEpisodes(query: query, descriptions: arguments["include_descriptions"] == .bool(true), limit: args.limit)
        case "get_now_playing": return .getNowPlaying
        case "get_queue": return .getQueue(args.page)
        case "get_next_episode": return .getNextEpisode
        case "queue_add":
            guard let placement = try AgentQueuePlacement(rawValue: args.string("placement")) else { throw AgentToolError.invalidArguments }
            return try .queueAdd(episode: args.string("episode_id"), placement: placement)
        case "queue_move": return try .queueMove(row: args.string("queue_item_id"), before: args.optionalString("before_queue_item_id"))
        case "queue_remove": return try .queueRemove(args.string("queue_item_id"))
        case "play_queue": return .playQueue
        case "play_episode": return try .playEpisode(args.string("episode_id"))
        case "play_latest": return try .playLatest(args.string("podcast_id"))
        case "playback_control":
            guard let action = try AgentControlAction(rawValue: args.string("action")) else { throw AgentToolError.invalidArguments }
            return .playbackControl(action)
        case "set_playback_speed":
            if case .double(let rate) = arguments["rate"] { return .setPlaybackSpeed(rate) }
            return try .setPlaybackSpeed(Double(args.int("rate")))
        case "set_sleep_timer":
            if try args.string("mode") == "minutes" { return try .setSleepTimer(.minutes(args.int("minutes"))) }
            guard arguments["minutes"] == nil else { throw AgentToolError.invalidArguments }
            return .setSleepTimer(.endOfEpisode)
        case "extend_sleep_timer": return try .extendSleepTimer(args.int("minutes"))
        case "cancel_sleep_timer": return .cancelSleepTimer
        default: throw AgentToolError.invalidArguments
        }
    }
}
