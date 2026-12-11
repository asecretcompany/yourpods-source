/// Validated destination for a mutable MCP call. Handles remain opaque here.
public enum AgentMutationRoute: Equatable, Sendable {
    case queueAdd(String, AgentQueuePlacement)
    case queueMove(String, String?)
    case queueRemove(String)
    case playQueue
    case playEpisode(String)
    case playLatest(String)
    case pause, stop, restart, skipForward, skipBackward, nextEpisode, nextChapter, previousChapter
    case speed(Double)
    case timerMinutes(Int), timerEndOfEpisode, extendTimer(Int), cancelTimer

    public init(_ call: AgentToolCall) throws {
        switch call {
        case .queueAdd(let episode, let placement): self = .queueAdd(episode, placement)
        case .queueMove(let row, let before): self = .queueMove(row, before)
        case .queueRemove(let row): self = .queueRemove(row)
        case .playQueue: self = .playQueue
        case .playEpisode(let episode): self = .playEpisode(episode)
        case .playLatest(let podcast): self = .playLatest(podcast)
        case .playbackControl(let action):
            self = switch action {
            case .pause: .pause
            case .stop: .stop
            case .restart: .restart
            case .skipForward: .skipForward
            case .skipBackward: .skipBackward
            case .nextEpisode: .nextEpisode
            case .nextChapter: .nextChapter
            case .previousChapter: .previousChapter
            }
        case .setPlaybackSpeed(let rate) where rate.isFinite && (0.5...3).contains(rate):
            self = .speed(rate)
        case .setSleepTimer(.minutes(let minutes)) where (1...480).contains(minutes):
            self = .timerMinutes(minutes)
        case .setSleepTimer(.endOfEpisode):
            self = .timerEndOfEpisode
        case .extendSleepTimer(let minutes) where (1...480).contains(minutes):
            self = .extendTimer(minutes)
        case .cancelSleepTimer:
            self = .cancelTimer
        default:
            throw AgentToolError.invalidArguments
        }
    }

    public var grant: AgentGrant {
        switch self {
        case .queueAdd, .queueMove, .queueRemove: .editUpNext
        default: .controlPlayback
        }
    }
}
