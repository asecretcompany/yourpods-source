import Foundation
import SwiftUI
import YourPodsAgentKit

@MainActor
final class MacAgentActions {
    private let library: MacAgentLibrary
    private let audio: AudioManager
    private let player: PlayerManager
    private let sleepTimer: SleepTimerManager

    init(library: MacAgentLibrary, audio: AudioManager, player: PlayerManager, podcast _: PodcastManager,
         sleepTimer: SleepTimerManager) {
        self.library = library
        self.audio = audio
        self.player = player
        self.sleepTimer = sleepTimer
    }

    func execute(_ call: AgentToolCall, context: MacAgentOperationContext) async throws -> AgentJSONValue {
        let route = try AgentMutationRoute(call)
        let authorization = AgentCommandAuthorization { context.allows(route.grant) }
        try requireAuthorization(authorization)
        try await perform(route, context: context, authorization: authorization)
        try requireAuthorization(authorization)
        return .object(["status": .string("ok")])
    }

    private func perform(_ route: AgentMutationRoute, context: MacAgentOperationContext,
                         authorization: AgentCommandAuthorization) async throws {
        switch route {
        case .queueAdd, .queueMove, .queueRemove, .playQueue, .playEpisode, .playLatest, .restart,
             .skipForward, .skipBackward, .nextEpisode, .nextChapter, .previousChapter:
            try await restoreQueue()
        default:
            break
        }
        switch route {
        case .queueAdd(let handle, let placement):
            let item = try await library.episode(for: handle, context: context)
            try requireAuthorization(authorization)
            guard MacAgentLibrary.isPublicEnclosure(item.audioUrl) else { throw AgentToolError.unavailable }
            try add(item, placement: placement)

        case .queueMove(let handle, let destination):
            let row = try await library.queueRow(for: handle, context: context)
            let before: QueueItem?
            if let destination {
                before = try await library.queueRow(for: destination, context: context)
            } else {
                before = nil
            }
            try requireAuthorization(authorization)
            try move(row, before: before)

        case .queueRemove(let handle):
            let row = try await library.queueRow(for: handle, context: context)
            try requireAuthorization(authorization)
            try await remove(row, authorization: authorization)

        case .playQueue:
            try await run(.playQueue, authorization: authorization)
            guard audio.currentItem != nil, audio.isPlaying || audio.intendsPlayback
            else { throw AgentToolError.unavailable }

        case .playEpisode(let handle):
            let item = try await library.episode(for: handle, context: context)
            try await play(item, authorization: authorization) {
                try? await self.library.episode(for: handle, context: context)
            }

        case .playLatest(let handle):
            let item = try await library.latest(for: handle, context: context)
            try await play(item, authorization: authorization) {
                try? await self.library.latest(for: handle, context: context)
            }

        case .pause: try await run(.pause, authorization: authorization)
        case .stop: try await run(.stop, authorization: authorization)
        case .restart: try await run(.restartEpisode, authorization: authorization)
        case .skipForward: try await run(.skipForward, authorization: authorization)
        case .skipBackward: try await run(.skipBackward, authorization: authorization)
        case .nextChapter: try await run(.nextChapter, authorization: authorization)
        case .previousChapter: try await run(.previousChapter, authorization: authorization)
        case .nextEpisode:
            guard let expected = audio.episodeNextWillPlay else { throw AgentToolError.unavailable }
            try await run(.nextEpisode, authorization: authorization)
            guard audio.currentItem?.matchesExactSource(expected) == true,
                  audio.isPlaying || audio.intendsPlayback else { throw AgentToolError.unavailable }

        case .speed(let rate): try await run(.setSpeed(Float(rate)), authorization: authorization)
        case .timerMinutes(let minutes): try await run(.setSleepTimer(minutes: minutes), authorization: authorization)
        case .timerEndOfEpisode:
            try requireAuthorization(authorization)
            sleepTimer.startEndOfEpisode()
        case .extendTimer(let minutes): try await run(.extendSleepTimer(minutes: minutes), authorization: authorization)
        case .cancelTimer: try await run(.cancelSleepTimer, authorization: authorization)
        }
    }

    private func play(_ item: QueueItem, authorization: AgentCommandAuthorization,
                      revalidate: @escaping @MainActor @Sendable () async -> QueueItem?) async throws {
        guard MacAgentLibrary.isPublicEnclosure(item.audioUrl) else { throw AgentToolError.unavailable }
        let exact = AgentCommandAuthorization(validateEpisode: { resolved in
            guard resolved.matchesExactSource(item), let latest = await revalidate() else { return false }
            return latest.matchesExactSource(resolved)
        }) { authorization.isCurrent }
        try await run(.playEpisode(feedUrl: item.podcastUrl, guid: item.id), authorization: exact)
    }

    private func run(_ command: SiriIntentCommand, authorization: AgentCommandAuthorization) async throws {
        try requireAuthorization(authorization)
        guard case .success = await SiriIntentBridge.shared.perform(command, authorization: authorization)
        else { throw AgentToolError.unavailable }
    }

    private func restoreQueue() async throws {
        do { try await audio.awaitQueueRestoration() }
        catch { throw AgentToolError.notReady }
    }

    private func add(_ item: QueueItem, placement: AgentQueuePlacement) throws {
        guard audio.queueRestorationState == .ready,
              !item.isClipRow, audio.currentItem?.id != item.id else { throw AgentToolError.unavailable }
        let existing = audio.queue.filter { $0.id == item.id }
        guard existing.count <= 1, existing.allSatisfy({ !$0.isClipRow && $0.matchesExactSource(item) })
        else { throw AgentToolError.unavailable }

        if let row = existing.first {
            // Keep the existing row's saved position and avoid enqueue/relisten bookkeeping.
            if placement == .next, let first = audio.queue.first, first.id != row.id {
                try move(row, before: first, validateDestination: false)
            }
            return
        }
        player.addToQueue(item, playNext: placement == .next)
        let edge = placement == .next ? audio.queue.first : audio.queue.last
        guard edge?.matchesExactSource(item) == true else { throw AgentToolError.unavailable }
    }

    private func move(_ row: QueueItem, before destination: QueueItem?, validateDestination: Bool = true) throws {
        guard isEditable(row) else { throw AgentToolError.unavailable }
        if let destination {
            if row.id == destination.id { throw AgentToolError.invalidArguments }
            if validateDestination && !isEditable(destination) { throw AgentToolError.unavailable }
        }
        let original = audio.queue.map(\.id)
        guard Set(original).count == original.count else { throw AgentToolError.unavailable }
        // A legitimate request can already be in the requested order.
        guard let arguments = IdentityReorder.arguments(
            moving: [row.id], before: destination?.id, in: original
        ) else { return }
        var expected = original
        expected.move(fromOffsets: arguments.from, toOffset: arguments.to)
        player.moveQueueItems(from: arguments.from, to: arguments.to)
        guard audio.queue.map(\.id) == expected else { throw AgentToolError.unavailable }
    }

    private func remove(_ row: QueueItem, authorization: AgentCommandAuthorization) async throws {
        guard isEditable(row), let removal = player.settingsManager?.queueRemovalAction
        else { throw AgentToolError.unavailable }
        let exact = AgentCommandAuthorization { authorization.isCurrent && self.isEditable(row) }
        let task: Task<Bool, Never>
        switch removal {
        case .removeOnly: task = player.removeFromQueue(row, authorization: exact)
        case .removeAndMarkPlayed: task = player.markQueuedEpisodeAsPlayed(row, authorization: exact)
        case .ask: throw AgentToolError.needsUserAction
        }
        let removed = await withTaskCancellationHandler {
            await task.value
        } onCancel: {
            task.cancel()
        }
        guard removed, !audio.queue.contains(where: { $0.matchesExactSource(row) })
        else { throw AgentToolError.unavailable }
    }

    private func isEditable(_ row: QueueItem) -> Bool {
        guard audio.queueRestorationState == .ready,
              !row.isClipRow, audio.currentItem?.id != row.id else { return false }
        let matches = audio.queue.filter { $0.id == row.id }
        return matches.count == 1 && matches[0].matchesExactSource(row)
    }

    private func requireAuthorization(_ authorization: AgentCommandAuthorization) throws {
        guard authorization.isCurrent else { throw AgentToolError.unavailable }
    }
}
