import Foundation
import Observation
import OSLog
import SwiftUI

@Observable @MainActor
final class MacTranscriptUIComposition: TranscriptPresentationProviding {
    /// `.macOS` keeps the original key; `.iOS` has its own, so the two never read each other's choice.
    static func preferGeneratedKey(for platform: DevicePlatform) -> String {
        switch platform {
        case .macOS: "mac.transcript.preferGenerated.v1"
        case .iOS: "transcript.preferGenerated.v1"
        }
    }
    static var preferGeneratedKey: String { preferGeneratedKey(for: .current) }
    private static let logger = Logger(subsystem: "com.asecretcompany.yourpods", category: "TranscriptBootstrap")
    private static let transcriptionLogger = Logger(subsystem: "com.yourpods", category: "transcription")

    let episodeResolver: PlaybackEpisodeResolver?
    private(set) var transcriptGenerator: (any TranscriptGenerating)?
    let expectsGenerator: Bool
    private(set) var actionOwner: TranscriptGenerationActionOwner?
    private(set) var localFiles: TranscriptLocalFileStore?
    private(set) var libraryStore: TranscriptLibraryStore?
    private(set) var publisherIndexer: DownloadedPublisherTranscriptIndexer?
    private(set) var bootstrapFailure: String?
    private(set) var isBootstrapping = false
    private(set) var isBootstrapped = false
    private(set) var preferGeneratedOnThisMac = false
    private(set) var preferenceRevision: UInt64 = 0
    /// Ultra's side of the reader. Set once at launch, after the store exists; nil answers every member's default.
    var ultraLookup: UltraTranscriptLookup?
    private let writePreference: @MainActor (String, Bool) -> Void
    /// The proof of verified downloads that Transcript Search plays from. Nil only for the generator-only test composition.
    let checkedSources: VerifiedLocalAudioSnapshot?
    private enum BootstrapResources: Sendable {
        case generator(any TranscriptGenerating)
        case services(MacTranscriptServices)
    }
    private let resourceFactory: @MainActor () async throws -> BootstrapResources
    @ObservationIgnored private var bootstrapTask: Task<Result<BootstrapResources, any Error>, Never>?
    @ObservationIgnored private var completionTasks: [UUID: Task<Void, Never>] = [:]
    @ObservationIgnored private var bootstrapToken: UUID?
    #if os(iOS)
    @ObservationIgnored private var isInBackground = false
    #endif

    init(generator: any TranscriptGenerating,
         readPreference: @escaping @MainActor (String) -> Bool?,
         writePreference: @escaping @MainActor (String, Bool) -> Void) {
        checkedSources = nil
        episodeResolver = nil
        expectsGenerator = true
        transcriptGenerator = generator
        actionOwner = TranscriptGenerationActionOwner(generator: generator)
        isBootstrapped = true
        resourceFactory = { .generator(generator) }
        self.writePreference = writePreference
        preferGeneratedOnThisMac = readPreference(Self.preferGeneratedKey) ?? false
    }

    init(resolver: PlaybackEpisodeResolver? = nil,
         readPreference: @escaping @MainActor (String) -> Bool?,
         writePreference: @escaping @MainActor (String, Bool) -> Void,
         generatorFactory: @escaping @MainActor () async throws -> any TranscriptGenerating) {
        checkedSources = nil
        episodeResolver = resolver
        expectsGenerator = true
        transcriptGenerator = nil
        actionOwner = nil
        resourceFactory = { .generator(try await generatorFactory()) }
        self.writePreference = writePreference
        preferGeneratedOnThisMac = readPreference(Self.preferGeneratedKey) ?? false
    }

    init(resolver: PlaybackEpisodeResolver? = nil,
         checkedSources: VerifiedLocalAudioSnapshot? = nil,
         expectsGenerator: Bool = true,
         readPreference: @escaping @MainActor (String) -> Bool?,
         writePreference: @escaping @MainActor (String, Bool) -> Void,
         servicesFactory: @escaping @MainActor () async throws -> MacTranscriptServices) {
        self.checkedSources = checkedSources
        episodeResolver = resolver
        self.expectsGenerator = expectsGenerator
        resourceFactory = { .services(try await servicesFactory()) }
        self.writePreference = writePreference
        preferGeneratedOnThisMac = readPreference(Self.preferGeneratedKey) ?? false
    }

    /// Share one asynchronous store/generator bootstrap across main and Settings scenes.
    func bootstrapIfNeeded() async {
        guard !isBootstrapped else { return }
        let token: UUID
        let task: Task<Result<BootstrapResources, any Error>, Never>
        if let bootstrapTask {
            task = bootstrapTask
            token = bootstrapToken ?? UUID()
            if bootstrapToken == nil { bootstrapToken = token }
        } else {
            token = UUID()
            bootstrapToken = token
            bootstrapFailure = nil
            isBootstrapping = true
            task = Task { @MainActor [resourceFactory] in
                do {
                    return .success(try await resourceFactory())
                } catch {
                    return .failure(error)
                }
            }
            bootstrapTask = task
        }

        let result = await task.value
        guard bootstrapToken == token else { return }
        switch result {
        case .success(let resources):
            install(resources)
            bootstrapFailure = nil
        case .failure(let error):
            Self.logger.error("Transcript generation bootstrap failed: \(String(describing: error), privacy: .private)")
            bootstrapFailure = String(localized: "transcription.bootstrapFailed", defaultValue: "Transcript generation could not be prepared.")
        }
        bootstrapTask = nil
        bootstrapToken = nil
        isBootstrapping = false
    }

    private func install(_ resources: BootstrapResources) {
        guard !isBootstrapped else { return }
        let generator: (any TranscriptGenerating)?
        let startGate: TranscriptStartGate?
        switch resources {
        case .generator(let value):
            generator = value
            startGate = nil
        case .services(let services):
            localFiles = services.localFiles
            publisherIndexer = services.publisherIndexer
            libraryStore = TranscriptLibraryStore(localFiles: services.localFiles,
                preferGenerated: { [weak self] in self?.preferGeneratedOnThisMac ?? false },
                preferenceRevision: { [weak self] in self?.preferenceRevision ?? 0 })
            generator = services.generator
            startGate = services.startGate
        }
        if let generator {
            transcriptGenerator = generator
            actionOwner = TranscriptGenerationActionOwner(generator: generator, startGate: startGate)
            #if os(iOS)
            if isInBackground, generator is BackgroundTranscriptJobRunner {
                actionOwner?.sceneDidEnterBackground()
            }
            #endif
        } else {
            Self.transcriptionLogger.info("Transcript store installed without a generator")
        }
        isBootstrapped = true
    }

    /// Stops pending requests and jobs that have no running system task. Does nothing on the Mac.
    func sceneDidEnterBackground() {
        #if os(iOS)
        isInBackground = true
        if let runner = transcriptGenerator as? BackgroundTranscriptJobRunner {
            actionOwner?.sceneDidEnterBackground()
            runner.sceneDidEnterBackground()
        }
        #endif
    }

    /// Reopens iOS admission for explicit requests without retrying cancelled work.
    func sceneDidBecomeActive() {
        #if os(iOS)
        isInBackground = false
        if transcriptGenerator is BackgroundTranscriptJobRunner { actionOwner?.sceneDidBecomeActive() }
        #endif
    }

    func recordOpenedPublisher(_ episode: TranscriptEpisodeDescriptor, cues: [TranscriptCue]) async {
        guard !Task.isCancelled else { return }
        await bootstrapIfNeeded()
        guard !Task.isCancelled else { return }
        await publisherIndexer?.recordOpenedPublisher(episode, cues: cues)
    }

    func savedRecord(for id: TranscriptEpisodeID, source: TranscriptRecordSource) async -> TranscriptRecord? {
        guard !Task.isCancelled else { return nil }
        await bootstrapIfNeeded()
        guard !Task.isCancelled else { return nil }
        return try? await localFiles?.record(for: id, source: source)
    }

    func checkedInputSource(for episode: TranscriptEpisodeDescriptor, currentItem: QueueItem?) -> DownloadSourceIdentity? {
        guard let checkedSources, let currentItem,
              currentItem.id == episode.id.guid, currentItem.podcastUrl == episode.id.feedURL,
              currentItem.audioUrl == episode.audioURL, currentItem.localFileUrl != nil,
              currentItem.localFileUrl == checkedSources.resolve(currentItem) else { return nil }
        return checkedSources.identity(for: episode)
    }

    /// Retain each bounded event task; a utility window never starts discovery or backfill.
    func recordVerifiedDownload(_ completion: VerifiedDownloadCompletion) {
        let token = UUID()
        completionTasks[token] = Task { @MainActor [weak self] in
            guard let self else { return }
            defer { completionTasks.removeValue(forKey: token) }
            await indexVerifiedDownload(completion)
        }
    }

    func cancelPublisherIndexing() {
        for task in completionTasks.values { task.cancel() }
    }

    private func indexVerifiedDownload(_ completion: VerifiedDownloadCompletion) async {
        guard !Task.isCancelled else { return }
        await bootstrapIfNeeded()
        guard !Task.isCancelled, let episodeResolver, let publisherIndexer else { return }
        do {
            let episode = try await episodeResolver.descriptor(for: completion.episodeID)
            try Task.checkCancellation()
            guard let episode,
                  !TranscriptDownloadedCandidateBuilder.match(
                    identities: [completion.episodeID.guid: completion.inputSource], episodes: [episode]).isEmpty else { return }
            await publisherIndexer.indexVerifiedDownload(completion, episode: episode)
        } catch {
            // A failed metadata projection cannot stop saved-record reading or playback.
        }
    }

    /// The reader's source inputs with this Mac's Prefer Generated setting folded in as the lowest-priority default: it
    /// fills a global key that reads as unset and is never written to the key. Present even without a lookup, so the setting
    /// still decides between this Mac's own transcript and the publisher's.
    func transcriptSourceInputs(for episode: TranscriptEpisodeDescriptor) -> TranscriptSourceInputs? {
        TranscriptSourceInputs.applyingMacPreference(ultraLookup?.inputs(episode), preferGenerated: preferGeneratedOnThisMac)
    }

    func chooseUltraSource(_ source: UltraSource, kind: UltraSourceKind, for episode: TranscriptEpisodeDescriptor) {
        ultraLookup?.choose(source, kind, episode)
    }

    func prepareUltraFiles(for episode: TranscriptEpisodeDescriptor) async {
        await ultraLookup?.prepare(episode)
    }

    func ultraTranscriptMayExist(for episode: TranscriptEpisodeDescriptor) -> Bool {
        ultraLookup?.mayExist(episode) ?? false
    }

    func ultraMeasuredDuration(for episode: TranscriptEpisodeDescriptor) -> Int? {
        ultraLookup?.measuredDurationSec(episode)
    }

    func ultraRatingTarget(for episode: TranscriptEpisodeDescriptor) -> UltraVoteTarget? {
        ultraLookup?.ratingTarget(episode)
    }

    func ultraVoteBook() -> UltraVoteBook? {
        ultraLookup?.votes()
    }

    func setPreferGeneratedOnThisMac(_ enabled: Bool) {
        guard preferGeneratedOnThisMac != enabled else { return }
        preferGeneratedOnThisMac = enabled
        preferenceRevision &+= 1
        writePreference(Self.preferGeneratedKey, enabled)
    }
}
