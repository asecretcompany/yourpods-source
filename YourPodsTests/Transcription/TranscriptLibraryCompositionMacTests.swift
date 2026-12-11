import XCTest
@testable import YourPods

@MainActor
final class TranscriptLibraryCompositionMacTests: XCTestCase {
    func test_servicesBootstrapSharesOwnedLifetimeRetriesFailureAndRetainsCanonicalResources() async throws {
        let local = TranscriptLocalFileStore(directory: URL(fileURLWithPath: "/memory/library"), fileAccess: LibraryMemoryFiles())
        let generator = CompositionGenerator(local: local)
        let indexer = Self.indexer(local: local)
        let entered = expectation(description: "bootstrap entered")
        let pause = CompositionPause(onEnter: { entered.fulfill() })
        var attempts = 0
        let composition = MacTranscriptUIComposition(readPreference: { _ in false }, writePreference: { _, _ in }, servicesFactory: {
            attempts += 1
            if attempts == 1 { await pause.wait(); throw CompositionFailure.unavailable }
            return MacTranscriptServices(generator: generator, localFiles: local, publisherIndexer: indexer)
        })
        let first = Task { await composition.bootstrapIfNeeded() }
        await fulfillment(of: [entered], timeout: 1)
        let second = Task { await composition.bootstrapIfNeeded() }
        first.cancel()
        await pause.release()
        await first.value
        await second.value
        XCTAssertEqual(attempts, 1)
        XCTAssertNotNil(composition.bootstrapFailure)
        XCTAssertNil(composition.localFiles)
        XCTAssertNil(composition.libraryStore)
        XCTAssertNil(composition.publisherIndexer)
        await composition.bootstrapIfNeeded()
        XCTAssertEqual(attempts, 2)
        XCTAssertTrue(composition.transcriptGenerator === generator)
        XCTAssertTrue(composition.localFiles === local)
        XCTAssertTrue(composition.publisherIndexer === indexer)
        let library = try XCTUnwrap(composition.libraryStore)
        await composition.bootstrapIfNeeded()
        XCTAssertTrue(composition.libraryStore === library)
        XCTAssertEqual(attempts, 2)
        try await local.save(libraryRecord())
        let snapshot = try await library.loadSnapshot()
        XCTAssertEqual(snapshot.records.count, 1)
        let publisher = await generator.transcript(for: libraryRecord().episode.id, source: .publisher)
        XCTAssertEqual(publisher?.items.first?.text, "common words")
    }

    func test_libraryUsesExistingLocalPreferenceAndRevisionWithoutPersistingAnotherPreference() async throws {
        let local = TranscriptLocalFileStore(directory: URL(fileURLWithPath: "/memory/library"), fileAccess: LibraryMemoryFiles())
        try await local.save(libraryRecord(source: .publisher))
        try await local.save(libraryRecord(source: .generatedOnThisMac))
        var preferences: [Bool] = []
        let composition = MacTranscriptUIComposition(readPreference: { _ in false }, writePreference: { _, value in preferences.append(value) }, servicesFactory: {
            MacTranscriptServices(generator: CompositionGenerator(local: local), localFiles: local, publisherIndexer: Self.indexer(local: local))
        })
        await composition.bootstrapIfNeeded()
        let library = try XCTUnwrap(composition.libraryStore)
        let publisher = try await library.loadSnapshot()
        XCTAssertEqual(publisher.records.first?.source, .publisher)
        composition.setPreferGeneratedOnThisMac(true)
        let generated = try await library.loadSnapshot()
        XCTAssertEqual(generated.records.first?.source, .generatedOnThisMac)
        XCTAssertEqual(composition.preferenceRevision, 1)
        XCTAssertEqual(preferences, [true])
        XCTAssertTrue(composition.libraryStore === library)
    }

    private static func indexer(local: TranscriptLocalFileStore) -> DownloadedPublisherTranscriptIndexer {
        DownloadedPublisherTranscriptIndexer(localFiles: local, inputIdentity: { _ in nil }, loadLiveDescriptor: { _ in nil }, fetch: { _, _ in nil }, prefetchPolicy: { _ in .fetch }, withSourceLease: { _, operation in try await operation() })
    }
}

private enum CompositionFailure: Error { case unavailable }

@MainActor
private final class CompositionGenerator: TranscriptGenerating {
    let speechIsAvailable = false
    let local: TranscriptLocalFileStore
    init(local: TranscriptLocalFileStore) { self.local = local }
    func readiness(for episode: TranscriptEpisodeDescriptor) async -> TranscriptGenerationReadiness { .speechUnavailable }
    func transcript(for id: TranscriptEpisodeID, source: TranscriptRecordSource) async -> Transcript? { try? await local.record(for: id, source: source)?.transcript }
    func generate(_ episode: TranscriptEpisodeDescriptor, progress: @escaping @MainActor (TranscriptGenerationProgress) -> Void) async throws -> Transcript { throw CompositionFailure.unavailable }
    func cancel(episodeID: TranscriptEpisodeID) {}
}

private actor CompositionPause {
    private var continuation: CheckedContinuation<Void, Never>?
    private var released = false
    private let onEnter: @Sendable () -> Void
    init(onEnter: @escaping @Sendable () -> Void) { self.onEnter = onEnter }
    func wait() async { onEnter(); if !released { await withCheckedContinuation { continuation = $0 } } }
    func release() { released = true; continuation?.resume(); continuation = nil }
}
