import Foundation

@MainActor
struct MacTranscriptServices: Sendable {
    let generator: (any TranscriptGenerating)?
    let localFiles: TranscriptLocalFileStore
    let publisherIndexer: DownloadedPublisherTranscriptIndexer
    var startGate: TranscriptStartGate? = nil
}
