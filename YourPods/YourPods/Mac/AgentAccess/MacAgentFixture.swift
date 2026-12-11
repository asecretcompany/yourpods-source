import Foundation
import Observation
import os
import YourPodsAgentKit

/// The private fixture transport. Ordinary app bundles have no fixture configuration.
@MainActor
@Observable
final class MacAgentFixture {
    private(set) static weak var launchedFixture: MacAgentFixture?
    private static let logger = Logger(subsystem: "com.yourpods", category: "MacAgentFixture")
    private let configuration: AgentTransportConfiguration
    let queueStore: QueueSnapshotStore
    private(set) var isBackgroundLaunch: Bool
    @ObservationIgnored private var listener: AgentSocketListener?

    private init(configuration: AgentTransportConfiguration, fixtureURL: URL) {
        self.configuration = configuration
        queueStore = QueueSnapshotStore(fileURL: fixtureURL, readOnly: true)
        // Launch Services strips launch arguments from sandboxed callers. The
        // dedicated group provides the verified helper's bounded launch signal.
        isBackgroundLaunch = configuration.consumeFixtureBackgroundLaunch()
        Self.logger.notice("Private agent fixture startup background=\(self.isBackgroundLaunch, privacy: .public)")
    }

    static func load(isTestHost: Bool, bundle: Bundle = .main) -> MacAgentFixture? {
        guard !isTestHost else { return nil }
        do {
            guard let configuration = try AgentTransportConfiguration.fixtureForApp(bundle: bundle),
                  let fixtureURL = bundle.url(forResource: "AgentQueueFixture", withExtension: "json")
            else { return nil }
            return MacAgentFixture(configuration: configuration, fixtureURL: fixtureURL)
        } catch {
            Self.logger.error("Could not verify the private agent fixture")
            return nil
        }
    }

    func start(audio: AudioManager) {
        Self.launchedFixture = self
        let queueStore = queueStore
        let listener = AgentSocketListener(configuration: configuration) { [weak audio] request in
            guard let audio else { return .unavailable }
            return await Self.respond(to: request, audio: audio, queueStore: queueStore)
        }
        do {
            try listener.start()
            self.listener = listener
        } catch {
            Self.logger.error("Could not start the private agent fixture listener")
        }
    }

    func stop() {
        listener?.stop()
        listener = nil
    }

    /// After the initial helper launch, SwiftUI can open the normal scene when the user activates the app.
    func completeBackgroundLaunch() {
        if isBackgroundLaunch { isBackgroundLaunch = false }
    }

    private static func respond(to request: AgentRequest, audio: AudioManager,
                                queueStore: QueueSnapshotStore) async -> AgentResponse {
        do {
            guard let snapshot = try await queueStore.load() else { return .unavailable }
            try await audio.restoreQueue()
            guard !Task.isCancelled else { return .unavailable }
            switch request {
            case .readiness:
                return .ready
            case .getNowPlaying:
                // The endpoint serves only its signed fixture. A later selection from
                // the UI must not cause it to disclose another item's title.
                guard !audio.isPlaying,
                      audio.currentItem?.id == snapshot.currentItem?.id,
                      audio.currentItem?.title == snapshot.currentItem?.title,
                      audio.currentItem?.podcastUrl == snapshot.currentItem?.podcastUrl,
                      audio.currentItem?.audioUrl == snapshot.currentItem?.audioUrl
                else { return .unavailable }
                return .nowPlaying(AgentNowPlaying(episode: audio.currentItem?.title))
            }
        } catch {
            return .unavailable
        }
    }
}
