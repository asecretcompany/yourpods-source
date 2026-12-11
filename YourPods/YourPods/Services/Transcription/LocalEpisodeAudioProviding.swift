import Foundation
import os

@MainActor
protocol LocalEpisodeAudioProviding: AnyObject {
    func resolveDownloadedAudio(for episode: TranscriptEpisodeDescriptor) async -> DownloadedAudioResolution
    func inputIdentity(for episode: TranscriptEpisodeDescriptor) async -> DownloadSourceIdentity?
}

/// Read-only source resolution, with value boundaries for hosted tests.
@MainActor
final class DownloadedEpisodeAudioProvider: LocalEpisodeAudioProviding {
    private static let logger = Logger(subsystem: "com.yourpods", category: "transcription")
    private let waitUntilReady: @MainActor () async throws -> Void
    private let localURL: @MainActor (String) -> URL?
    private let fileExists: @Sendable (URL) async throws -> Bool
    private let verifiedIdentity: @Sendable (String, URL) async throws -> DownloadSourceIdentity?

    /// Inject read-only boundaries; initialization and source mutations remain owned elsewhere.
    init(waitUntilReady: @escaping @MainActor () async throws -> Void,
         localURL: @escaping @MainActor (String) -> URL?,
         fileExists: @escaping @Sendable (URL) async throws -> Bool,
         verifiedIdentity: @escaping @Sendable (String, URL) async throws -> DownloadSourceIdentity?) {
        self.waitUntilReady = waitUntilReady
        self.localURL = localURL
        self.fileExists = fileExists
        self.verifiedIdentity = verifiedIdentity
    }

    /// Use the same provenance owner and GUID map as the app's download service.
    convenience init(downloadManager: DownloadManager) {
        let sources = downloadManager.sourceMetadataStore
        let files = DownloadedAudioFileProbe()
        self.init(waitUntilReady: { try await downloadManager.waitUntilReady() },
            localURL: { downloadManager.localUrl(for: $0) },
            fileExists: { try await files.exists($0) },
            verifiedIdentity: { guid, url in try await sources.verifiedIdentity(guid: guid, fileURL: url) })
    }

    /// Resolve only verified local input, without installing, downloading or repairing anything.
    func resolveDownloadedAudio(for episode: TranscriptEpisodeDescriptor) async -> DownloadedAudioResolution {
        await resolve(episode).resolution
    }

    /// Return proof only when the current file matches the exact feed and original audio URL.
    func inputIdentity(for episode: TranscriptEpisodeDescriptor) async -> DownloadSourceIdentity? {
        await resolve(episode).identity
    }

    private func resolve(_ episode: TranscriptEpisodeDescriptor) async
        -> (resolution: DownloadedAudioResolution, identity: DownloadSourceIdentity?) {
        do {
            try Task.checkCancellation()
            try await waitUntilReady()
            try Task.checkCancellation()
            guard let url = localURL(episode.id.guid) else { return (.missing, nil) }
            guard url.isFileURL else { return (.sourceMismatch, nil) }
            guard try await fileExists(url) else { return (.missing, nil) }
            try Task.checkCancellation()
            guard let identity = try await verifiedIdentity(episode.id.guid, url) else {
                return (.sourceMismatch, nil)
            }
            try Task.checkCancellation()
            guard identity.podcastURL == episode.id.feedURL else { return (.sourceConflict, nil) }
            guard identity.originalAudioURL == episode.audioURL else { return (.sourceMismatch, nil) }
            return (.available(url), identity)
        } catch {
            Self.logger.debug("Local transcription source could not be verified; a later lookup may retry")
            return (.sourceMismatch, nil)
        }
    }
}

/// Local resource reads stay off the main actor, including stale-map absence checks.
private actor DownloadedAudioFileProbe {
    func exists(_ url: URL) throws -> Bool {
        try Task.checkCancellation()
        do {
            let values = try url.resourceValues(forKeys: [.isRegularFileKey])
            try Task.checkCancellation()
            return values.isRegularFile == true
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile {
            try Task.checkCancellation()
            return false
        }
    }
}
