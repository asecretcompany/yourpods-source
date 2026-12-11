import Testing
@testable import YourPodsAgentKit

struct AgentMutationRouteTests {
    @Test(arguments: [
        (AgentToolCall.queueAdd(episode: "episode", placement: .next), AgentGrant.editUpNext, AgentMutationRoute.queueAdd("episode", .next)),
        (.queueAdd(episode: "episode", placement: .end), .editUpNext, .queueAdd("episode", .end)),
        (.queueMove(row: "source", before: "target"), .editUpNext, .queueMove("source", "target")),
        (.queueMove(row: "source", before: nil), .editUpNext, .queueMove("source", nil)),
        (.queueRemove("item"), .editUpNext, .queueRemove("item")),
        (.playQueue, .controlPlayback, .playQueue),
        (.playEpisode("episode"), .controlPlayback, .playEpisode("episode")),
        (.playLatest("podcast"), .controlPlayback, .playLatest("podcast")),
        (.playbackControl(.pause), .controlPlayback, .pause),
        (.playbackControl(.stop), .controlPlayback, .stop),
        (.playbackControl(.restart), .controlPlayback, .restart),
        (.playbackControl(.skipForward), .controlPlayback, .skipForward),
        (.playbackControl(.skipBackward), .controlPlayback, .skipBackward),
        (.playbackControl(.nextEpisode), .controlPlayback, .nextEpisode),
        (.playbackControl(.nextChapter), .controlPlayback, .nextChapter),
        (.playbackControl(.previousChapter), .controlPlayback, .previousChapter),
        (.setPlaybackSpeed(1.25), .controlPlayback, .speed(1.25)),
        (.setSleepTimer(.minutes(15)), .controlPlayback, .timerMinutes(15)),
        (.setSleepTimer(.endOfEpisode), .controlPlayback, .timerEndOfEpisode),
        (.extendSleepTimer(12), .controlPlayback, .extendTimer(12)),
        (.cancelSleepTimer, .controlPlayback, .cancelTimer),
    ])
    func mapsTypedToolToNativeDestinationAndGrant(call: AgentToolCall, grant: AgentGrant, expected: AgentMutationRoute) {
        let actual = try? AgentMutationRoute(call)
        #expect(actual == expected)
        #expect(actual?.grant == grant)
    }

    @Test(arguments: [AgentToolCall.setPlaybackSpeed(.infinity), .setPlaybackSpeed(0.2), .setSleepTimer(.minutes(0)), .extendSleepTimer(481)])
    func rejectsInvalidTypedInputs(call: AgentToolCall) {
        #expect(throws: AgentToolError.invalidArguments) { _ = try AgentMutationRoute(call) }
    }

    @Test func readsHaveNoMutationDestination() {
        #expect(throws: AgentToolError.invalidArguments) { _ = try AgentMutationRoute(.getNowPlaying) }
    }
}
