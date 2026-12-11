import Testing
@testable import YourPodsAgentKit

extension AgentToolCatalogTests {
    @Test func grantsPublishOnlyTheAllowedToolsAndStrictSchemas() throws {
        let reads = ["list_podcasts", "list_episodes", "get_episode", "search_episodes", "get_now_playing", "get_queue", "get_next_episode"]
        let edits = ["queue_add", "queue_move", "queue_remove"]
        let plays = ["play_queue", "play_episode", "play_latest", "playback_control", "set_playback_speed", "set_sleep_timer", "extend_sleep_timer", "cancel_sleep_timer"]
        let grantCases: [(Set<AgentGrant>, [String])] = [
            (Set<AgentGrant>(), []), ([.controlPlayback], []), ([.readLibrary], reads),
            ([.readLibrary, .editUpNext], reads + edits), ([.readLibrary, .controlPlayback], reads + plays),
            (Set(AgentGrant.allCases), reads + edits + plays)
        ]
        for (grants, names) in grantCases {
            let tools = AgentToolCatalog.descriptors(grants: grants)
            #expect(tools.map(\.name).sorted() == names.sorted())
            for tool in tools {
                guard case .object(let schema) = tool.inputSchema else { Issue.record("Invalid schema"); continue }
                #expect(schema["additionalProperties"] == .bool(false))
                #expect(tool.readOnly == reads.contains(tool.name))
                let requiredGrant = try AgentToolCatalog.requiredGrant(for: tool.name)
                #expect(grants.contains(requiredGrant))
            }
        }
    }

    @Test func everyCatalogEntryDecodesIntoItsTypedAppAction() throws {
        let page = AgentPage(limit: 20, cursor: nil)
        let cases: [(String, [String: AgentJSONValue], AgentToolCall)] = [
            ("list_podcasts", [:], .listPodcasts(page)),
            ("list_episodes", ["podcast_id": .string("p"), "limit": .int(50), "cursor": .string("c")],
             .listEpisodes(podcast: "p", page: .init(limit: 50, cursor: "c"))),
            ("get_episode", ["episode_id": .string("e")], .getEpisode("e")),
            ("search_episodes", ["query": .string("ear"), "include_descriptions": .bool(true)],
             .searchEpisodes(query: "ear", descriptions: true, limit: 20)),
            ("get_now_playing", [:], .getNowPlaying), ("get_queue", [:], .getQueue(page)),
            ("get_next_episode", [:], .getNextEpisode),
            ("queue_add", ["episode_id": .string("e"), "placement": .string("next")], .queueAdd(episode: "e", placement: .next)),
            ("queue_move", ["queue_item_id": .string("r")], .queueMove(row: "r", before: nil)),
            ("queue_remove", ["queue_item_id": .string("r")], .queueRemove("r")), ("play_queue", [:], .playQueue),
            ("play_episode", ["episode_id": .string("e")], .playEpisode("e")),
            ("play_latest", ["podcast_id": .string("p")], .playLatest("p")),
            ("playback_control", ["action": .string("skip_backward")], .playbackControl(.skipBackward)),
            ("set_playback_speed", ["rate": .double(0.5)], .setPlaybackSpeed(0.5)),
            ("set_sleep_timer", ["mode": .string("end_of_episode")], .setSleepTimer(.endOfEpisode)),
            ("set_sleep_timer", ["mode": .string("minutes"), "minutes": .int(480)], .setSleepTimer(.minutes(480))),
            ("extend_sleep_timer", ["minutes": .int(1)], .extendSleepTimer(1)), ("cancel_sleep_timer", [:], .cancelSleepTimer)
        ]
        for (name, arguments, expected) in cases {
            #expect((try? AgentToolCatalog.decode(name: name, arguments: arguments)) == expected, "\(name)")
        }
    }

    @Test func malformedArgumentsNeverBecomePlayerActions() {
        let cases: [(String, [String: AgentJSONValue])] = [
            ("refresh", [:]), ("play_queue", ["ignored": .null]),
            ("list_podcasts", ["limit": .int(0)]), ("get_queue", ["limit": .int(51)]),
            ("get_queue", ["limit": .bool(true)]), ("search_episodes", ["query": .string("ab")]),
            ("queue_add", ["episode_id": .string("e"), "placement": .string("first")]),
            ("queue_move", ["queue_item_id": .string("r"), "before_queue_item_id": .null]),
            ("play_episode", [:]), ("playback_control", ["action": .string("clear")]),
            ("set_playback_speed", ["rate": .double(.nan)]), ("set_playback_speed", ["rate": .double(3.1)]),
            ("set_sleep_timer", ["mode": .string("end_of_episode"), "minutes": .int(2)]),
            ("set_sleep_timer", ["mode": .string("minutes")]), ("extend_sleep_timer", ["minutes": .double(1.5)]),
            ("extend_sleep_timer", ["minutes": .int(481)])
        ]
        for (name, args) in cases {
            #expect(throws: AgentToolError.invalidArguments) { try AgentToolCatalog.decode(name: name, arguments: args) }
        }
    }
}
