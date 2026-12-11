import Foundation
import YourPodsAgentKit

/// A separately signed archive exercises real authorization against an isolated player.
@MainActor
final class MacAgentAuthorizationFixture: MacUnlockStateProviding {
    let queueStore: QueueSnapshotStore
    let initialConsentURL: URL?
    let channel: BuildChannel = .development
    private let lockMarker: URL

    private init(queueURL: URL, initialConsentURL: URL?, supportDirectory: URL) {
        queueStore = QueueSnapshotStore(fileURL: queueURL, readOnly: true)
        self.initialConsentURL = initialConsentURL
        lockMarker = supportDirectory.appendingPathComponent("authorization-fixture-locked")
    }

    var macUnlocked: Bool { !FileManager.default.fileExists(atPath: lockMarker.path) }

    static func load(isTestHost: Bool, bundle: Bundle = .main) -> MacAgentAuthorizationFixture? {
        guard !isTestHost, AgentTransportConfiguration.isSignedAuthorizationFixture(bundle: bundle),
              let queue = bundle.url(forResource: "AgentQueueFixture", withExtension: "json"),
              let directory = try? MacAgentConsentStorage.supportDirectory() else { return nil }
        return .init(queueURL: queue,
                     initialConsentURL: bundle.url(forResource: "AgentConsentFixture", withExtension: "json"),
                     supportDirectory: directory)
    }

    func respond(to operation: AgentOperation, audio: AudioManager) async -> AgentOperationResult {
        switch operation {
        case .discover:
            return .tools([.init(name: "get_now_playing", description: "Read the isolated fixture player.",
                                 inputSchema: .object(["type": .string("object"), "additionalProperties": .bool(false)]),
                                 readOnly: true, destructive: false, idempotent: true)])
        case .call(let name, let arguments):
            guard name == "get_now_playing", arguments.isEmpty else { return .failure(.invalidArguments) }
            do {
                guard let snapshot = try await queueStore.load() else { return .failure(.notReady) }
                try await audio.restoreQueue()
                guard !audio.isPlaying,
                      audio.currentItem?.id == snapshot.currentItem?.id,
                      audio.currentItem?.title == snapshot.currentItem?.title,
                      audio.currentItem?.podcastUrl == snapshot.currentItem?.podcastUrl,
                      audio.currentItem?.audioUrl == snapshot.currentItem?.audioUrl
                else { return .failure(.unavailable) }
                return .success(.object(["episode": audio.currentItem.map { .string($0.title) } ?? .null]))
            } catch {
                return .failure(.notReady)
            }
        }
    }
}
